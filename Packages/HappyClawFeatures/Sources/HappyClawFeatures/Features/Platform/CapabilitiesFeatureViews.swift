import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

struct SkillsFeatureView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @State private var searchText = ""

    private var filtered: [SkillItem] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return store.skills }
        return store.skills.filter {
            $0.name.lowercased().contains(q) || ($0.description?.lowercased().contains(q) ?? false)
        }
    }

    var body: some View {
        List {
            DomainLoadErrorRow(keys: ["skills"])
            if filtered.isEmpty {
                if !searchText.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                        .listRowBackground(Color.clear)
                } else {
                    ContentUnavailableView(
                        "暂无已安装技能",
                        systemImage: "wand.and.stars",
                        description: Text("在 HappyClaw 服务端安装或同步 Skills 后即可在这里启停管理。")
                    )
                    .listRowBackground(Color.clear)
                }
            } else {
                Section("Skills（\(filtered.count)）") {
                    ForEach(filtered) { skill in
                        Toggle(
                            isOn: Binding(
                                get: { skill.enabled },
                                set: { _ in Task { await store.toggleSkill(skill) } }
                            )
                        ) {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(skill.name)
                                        .font(.subheadline.weight(.semibold))
                                    if let source = skill.source {
                                        HCStatusBadge(source, tone: .neutral)
                                    }
                                }
                                if let desc = skill.description, !desc.isEmpty {
                                    Text(desc)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                            }
                        }
                        .tint(palette.accent)
                    }
                }
            }
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        #endif
        .searchable(text: $searchText, prompt: "搜索 Skill 名称或描述")
        .navigationTitle("Skills 技能库")
        .task { await store.loadCapabilitiesIfNeeded() }
        .refreshable { await store.loadCapabilitiesIfNeeded(force: true) }
    }
}

struct McpServersFeatureView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @State private var searchText = ""

    private var filtered: [McpServerItem] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return store.mcpServers }
        return store.mcpServers.filter { $0.name.lowercased().contains(q) }
    }

    var body: some View {
        List {
            DomainLoadErrorRow(keys: ["mcp"])
            if filtered.isEmpty {
                if !searchText.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                        .listRowBackground(Color.clear)
                } else {
                    ContentUnavailableView(
                        "暂无 MCP 服务器",
                        systemImage: "puzzlepiece.extension",
                        description: Text("连接外部 MCP 服务以扩展文件、日历、知识库或智能家居工具。")
                    )
                    .listRowBackground(Color.clear)
                }
            } else {
                Section("MCP 服务器（\(filtered.count)）") {
                    ForEach(filtered) { server in
                        Toggle(
                            isOn: Binding(
                                get: { server.enabled },
                                set: { _ in Task { await store.toggleMcpServer(server) } }
                            )
                        ) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(server.name)
                                    .font(.subheadline.weight(.semibold))
                                HStack(spacing: 6) {
                                    HCStatusBadge(server.transport ?? "stdio", tone: .neutral)
                                    if let tools = server.toolCount {
                                        HCStatusBadge("\(tools) 工具", tone: .accent)
                                    }
                                    HCStatusBadge(
                                        server.enabled ? (server.status ?? "connected") : "已停用",
                                        tone: server.enabled ? .success : .neutral,
                                        showDot: true
                                    )
                                }
                            }
                        }
                        .tint(palette.accent)
                    }
                }
            }
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        #endif
        .searchable(text: $searchText, prompt: "搜索 MCP 服务器")
        .navigationTitle("MCP 服务器")
        .task { await store.loadCapabilitiesIfNeeded() }
        .refreshable { await store.loadCapabilitiesIfNeeded(force: true) }
    }
}

struct PluginsFeatureView: View {
    @Environment(AppStore.self) private var store
    @State private var searchText = ""

    private var filtered: [PluginItem] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return store.plugins }
        return store.plugins.filter {
            $0.name.lowercased().contains(q) || ($0.description?.lowercased().contains(q) ?? false)
        }
    }

    var body: some View {
        List {
            DomainLoadErrorRow(keys: ["plugins"])
            if filtered.isEmpty {
                if !searchText.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                        .listRowBackground(Color.clear)
                } else {
                    ContentUnavailableView(
                        "暂无已安装插件",
                        systemImage: "shippingbox",
                        description: Text("从 HappyClaw 插件市场安装扩展包后会显示在这里。")
                    )
                    .listRowBackground(Color.clear)
                }
            } else {
                Section("插件（\(filtered.count)）") {
                    ForEach(filtered) { plugin in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(plugin.name)
                                    .font(.subheadline.weight(.semibold))
                                Spacer()
                                HCStatusBadge(plugin.enabled ? "已启用" : "已禁用", tone: plugin.enabled ? .success : .neutral)
                            }
                            if let market = plugin.marketplace {
                                Text(market)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            if let desc = plugin.description, !desc.isEmpty {
                                Text(desc)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        #endif
        .searchable(text: $searchText, prompt: "搜索插件")
        .navigationTitle("插件市场")
        .task { await store.loadCapabilitiesIfNeeded() }
        .refreshable { await store.loadCapabilitiesIfNeeded(force: true) }
    }
}

struct ChannelsFeatureView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @State private var searchText = ""

    private var filtered: [ChannelAccountItem] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return store.channelAccounts }
        return store.channelAccounts.filter {
            $0.name.lowercased().contains(q) || $0.provider.lowercased().contains(q)
        }
    }

    var body: some View {
        List {
            DomainLoadErrorRow(keys: ["channels"])
            if filtered.isEmpty {
                if !searchText.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                        .listRowBackground(Color.clear)
                } else {
                    ContentUnavailableView(
                        "暂无 IM 渠道账号",
                        systemImage: "antenna.radiowaves.left.and.right",
                        description: Text("在 HappyClaw 绑定飞书、Telegram、Discord、微信或 QQ 机器人即可实现多端协同。")
                    )
                    .listRowBackground(Color.clear)
                }
            } else {
                Section("渠道账号（\(filtered.count)）") {
                    ForEach(filtered) { ch in
                        HStack(spacing: 12) {
                            Image(systemName: icon(for: ch.provider))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(palette.accent)
                                .frame(width: 34, height: 34)
                                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(palette.accentSoft))

                            VStack(alignment: .leading, spacing: 2) {
                                Text(ch.name)
                                    .font(.subheadline.weight(.semibold))
                                Text(ch.pairedCount > 0
                                    ? "\(ch.provider.uppercased()) · 已挂载 \(ch.pairedCount) 个群/会话"
                                    : "\(ch.provider.uppercased()) · 状态 \(ch.status)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            HCStatusBadge(
                                ch.enabled ? "在线" : "未启用",
                                tone: ch.enabled ? .success : .neutral,
                                showDot: true
                            )
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        #endif
        .searchable(text: $searchText, prompt: "搜索 IM 渠道账号")
        .navigationTitle("IM 渠道挂载")
        .task { await store.loadCapabilitiesIfNeeded() }
        .refreshable { await store.loadCapabilitiesIfNeeded(force: true) }
    }

    private func icon(for provider: String) -> String {
        switch provider.lowercased() {
        case "feishu": return "paperplane.fill"
        case "telegram": return "location.north.fill"
        case "discord": return "headphones"
        default: return "message.fill"
        }
    }
}
