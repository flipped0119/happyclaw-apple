import SwiftUI
import UniformTypeIdentifiers
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit

struct SkillsFeatureView: View {
    @Environment(AppStore.self) private var store
    var workspace: String? = nil
    @State private var localSkills: [SkillItem] = []
    @State private var query = ""
    @State private var results: [SkillSearchResult] = []
    @State private var detail = ""
    @State private var showingDetail = false
    @State private var installing = false
    @State private var deleting: SkillItem?
    private var items: [SkillItem] { workspace == nil ? store.skills : localSkills }
    var body: some View {
        List {
            DomainLoadErrorRow(keys: ["skills"])
            ManagementError(key: "skillsManage")
            ManagementError(key: "skillSearch")
            if !store.canManageCapabilities { PermissionNotice() }
            Section("已安装技能") {
                if items.isEmpty { Text("暂无技能，可安装新的 Skill") }
                ForEach(items.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || ($0.description?.localizedCaseInsensitiveContains(query) ?? false) }) { skill in
                    VStack(alignment: .leading) {
                        Button(skill.name) {
                            Task {
                                guard let client = store.apiClient, workspace == nil else { detail = skill.description ?? "工作区技能"; showingDetail = true; return }
                                if let value = await store.managementValue(key: "skillsManage", operation: { try await client.skillDetail(id: skill.id, source: skill.source) }) {
                                    detail = value["content"].string; showingDetail = true
                                }
                            }
                        }.frame(minHeight: 44)
                        Text(skill.description ?? "").font(.caption)
                        if store.canManageCapabilities && (workspace != nil || skill.source == "user") {
                            Toggle("启用 \(skill.name)", isOn: Binding(get: { skill.enabled }, set: { enabled in Task {
                                if let workspace {
                                    if await store.managementAction(key: "skillsManage", operation: { try await $0.toggleWorkspaceSkill(jid: workspace, id: skill.id, enabled: enabled) }) { await reload() }
                                } else { await store.toggleSkill(skill) }
                            } })).frame(minHeight: 44)
                            Button("删除 \(skill.name)", role: .destructive) { deleting = skill }.frame(minHeight: 44)
                        } else { PermissionNotice(text: "\(skill.source ?? "系统")技能只读") }
                    }
                }
            }
            if workspace == nil && !query.isEmpty {
                Section("在线搜索") {
                    Button("搜索在线 Skills") { Task { await search() } }.frame(minHeight: 44)
                    ForEach(results) { item in
                        VStack(alignment: .leading) {
                            Text(item.package).font(.headline)
                            Text(item.description ?? "").font(.caption)
                            Button("查看 \(item.package) 详情") { Task {
                                guard let client = store.apiClient else { return }
                                if let value = await store.managementValue(key: "skillSearch", operation: { try await client.searchedSkillDetail(item) }) {
                                    detail = value["readme"].string; showingDetail = true
                                }
                            } }.frame(minHeight: 44)
                            Button("安装 \(item.package)") { Task {
                                if await store.managementAction(key: "skillsManage", operation: { try await $0.installSkill(package: item.package) }) { await reload() }
                            } }.frame(minHeight: 44).disabled(!store.canManageCapabilities)
                        }
                    }
                }
            }
        }
        .hcGroupedListStyle()
        .navigationTitle(workspace == nil ? "Skills 技能库" : "工作区技能")
        .searchable(text: $query, prompt: "搜索技能")
        .toolbar { if store.canManageCapabilities { Button("安装技能", systemImage: "plus") { installing = true }.frame(minHeight: 44) } }
        .sheet(isPresented: $installing, onDismiss: { Task { await reload() } }) { SkillInstallSheet(workspace: workspace).id(store.systemIdentityGeneration) }
        .sheet(isPresented: $showingDetail) { NavigationStack { ScrollView { Text(detail.isEmpty ? "暂无详情" : detail).textSelection(.enabled).padding() }.navigationTitle("技能详情").toolbar { Button("关闭") { showingDetail = false }.frame(minHeight: 44) } } }
        .confirmationDialog("删除技能？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
            Button("删除技能", role: .destructive) { if let item = deleting { Task {
                if await store.managementAction(key: "skillsManage", operation: { try await $0.deleteSkill(id: item.id, workspace: workspace) }) { await reload() }
            } } }
        }
        .task { await reload() }.refreshable { await reload() }
    }
    private func reload() async {
        if let workspace, let client = store.apiClient {
            localSkills = await store.managementValue(key: "skillsManage") { try await client.workspaceSkills(jid: workspace) } ?? localSkills
        } else { await store.loadCapabilitiesIfNeeded(force: true) }
    }
    private func search() async {
        guard !store.isDemoMode, let client = store.apiClient else { store.domainErrors["skillSearch"] = "Demo 不提供在线搜索，请连接服务器"; return }
        let searched = query
        let value = await store.managementValue(key: "skillSearch") { try await client.searchSkills(query: searched) }
        if query == searched, let value { results = value }
    }
}

struct SkillInstallSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    var workspace: String?
    @State private var source = "package"
    @State private var package = ""
    @State private var ref = ""
    @State private var subdirectory = ""
    @State private var pickingArchive = false
    var body: some View {
        NavigationStack {
            Form {
                ManagementError(key: "skillsManage")
                Picker("安装来源", selection: $source) {
                    Text("技能包 / GitHub").tag("package")
                    if workspace == nil { Text("Git 仓库").tag("git"); Text("ZIP 压缩包").tag("archive") }
                }
                if source != "archive" {
                    TextField(source == "git" ? "Git URL" : "owner/repo 或 GitHub URL", text: $package).autocorrectionDisabled()
                    if source == "git" { TextField("分支或标签（可选）", text: $ref); TextField("子目录（可选）", text: $subdirectory) }
                    Button("安装技能") { Task { await install() } }.frame(minHeight: 44).disabled(package.isEmpty || store.workflowBusyKeys.contains("skillsManage"))
                } else {
                    Button("选择 ZIP 并安装") { pickingArchive = true }.frame(minHeight: 44)
                    Text("导入到个人技能库，已存在同名技能时由服务器拒绝覆盖。可以使用 Git 导入指定分支或子目录。")
                }
                if store.isDemoMode { PermissionNotice(text: "Demo 中安装不可用，请连接服务器") }
            }.navigationTitle("安装 Skill")
            .toolbar { Button("关闭") { dismiss() }.frame(minHeight: 44) }
            .fileImporter(isPresented: $pickingArchive, allowedContentTypes: [.zip]) { result in
                let generation = store.systemIdentityGeneration
                Task {
                    do {
                        let url = try result.get(); let access = url.startAccessingSecurityScopedResource()
                        defer { if access { url.stopAccessingSecurityScopedResource() } }
                        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                        guard size <= 10 * 1024 * 1024 else { throw ManagementLogic.ValidationError("压缩包不能超过 10 MB") }
                        let data = try Data(contentsOf: url)
                        if await store.managementAction(key: "skillsManage", operation: { try await $0.importSkillArchive(data, filename: url.lastPathComponent) }) { dismiss() }
                    } catch { if store.isCurrentGeneration(generation) { store.domainErrors["skillsManage"] = error.localizedDescription } }
                }
            }
        }
    }
    private func install() async {
        if await store.managementAction(key: "skillsManage", operation: { client in
            if source == "git" { try await client.importGitSkills(url: package, ref: ref, subdirectory: subdirectory) }
            else { try await client.installSkill(package: package, workspace: workspace) }
        }) { dismiss() }
    }
}

struct McpServersFeatureView: View {
    @Environment(AppStore.self) private var store
    var workspace: String? = nil
    @State private var servers: [ManagedMCP] = []
    @State private var searchText = ""
    @State private var editing: ManagedMCP?
    @State private var adding = false
    @State private var deleting: ManagedMCP?
    var body: some View {
        List {
            ManagementError(key: "mcpManage")
            if !store.canManageCapabilities { PermissionNotice() }
            if servers.isEmpty { Text("暂无 MCP 服务器") }
            ForEach(servers.filter { searchText.isEmpty || $0.id.localizedCaseInsensitiveContains(searchText) }, id: \.sourceKey) { server in
                VStack(alignment: .leading) {
                    Text(server.id).font(.headline)
                    Text("\(server.source ?? "工作区") · \(server.type ?? "stdio")").font(.caption)
                    if store.canManageMCP(server) {
                        Toggle("启用 \(server.id)", isOn: Binding(get: { server.enabled ?? true }, set: { enabled in Task {
                            if await store.managementAction(key: "mcpManage", operation: { try await $0.saveMCP(.object(["enabled": .bool(enabled)]), id: server.id, source: server.source ?? "user", workspace: workspace) }) { await reload() }
                        } })).frame(minHeight: 44)
                        Button("编辑 \(server.id)") { editing = server }.frame(minHeight: 44)
                        Button("删除 \(server.id)", role: .destructive) { deleting = server }.frame(minHeight: 44)
                    } else { PermissionNotice(text: "系统 MCP 仅管理员可修改") }
                }
            }
        }.hcGroupedListStyle().searchable(text: $searchText, prompt: "搜索 MCP 服务器").navigationTitle(workspace == nil ? "MCP 服务器" : "工作区 MCP")
        .toolbar { if store.canManageCapabilities { Button("新增 MCP", systemImage: "plus") { adding = true }.frame(minHeight: 44) } }
        .sheet(isPresented: $adding, onDismiss: { Task { await reload() } }) { MCPEditor(workspace: workspace).id(store.systemIdentityGeneration) }
        .sheet(item: $editing, onDismiss: { Task { await reload() } }) { MCPEditor(server: $0, workspace: workspace).id(store.systemIdentityGeneration) }
        .confirmationDialog("删除 MCP 服务器？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
            Button("删除 MCP", role: .destructive) { if let value = deleting { Task {
                if await store.managementAction(key: "mcpManage", operation: { try await $0.deleteMCP(id: value.id, source: value.source ?? "user", workspace: workspace) }) { await reload() }
            } } }
        }.task { await reload() }.refreshable { await reload() }
    }
    private func reload() async {
        if store.isDemoMode { servers = HappyClawFixtures.managedMCP; return }
        guard let client = store.apiClient else { return }
        if let value = await store.managementValue(key: "mcpManage", operation: { try await client.managedMCPServers(workspace: workspace) }) { servers = value }
    }
}

struct PluginsFeatureView: View {
    @Environment(AppStore.self) private var store
    @State private var catalog: HCJSON = .null
    @State private var searchText = ""
    var body: some View {
        List {
            ManagementError(key: "pluginsManage")
            if !store.canManageCapabilities { PermissionNotice() }
            Section("已安装插件") {
                ForEach(store.plugins.filter { searchText.isEmpty || $0.name.localizedCaseInsensitiveContains(searchText) || ($0.description?.localizedCaseInsensitiveContains(searchText) ?? false) }) { item in
                    Toggle(item.name, isOn: Binding(get: { item.enabled }, set: { enabled in Task {
                        if await store.managementAction(key: "pluginsManage", operation: { try await $0.setPluginEnabled(id: item.id, enabled: enabled) }) { await store.loadCapabilitiesIfNeeded(force: true) }
                    } })).frame(minHeight: 44).disabled(!store.canManageCapabilities)
                    if let description = item.description { Text(description).font(.caption) }
                }
            }
            Section("Catalog") {
                if catalog["plugins"].object.isEmpty { Text("暂无可浏览的插件") }
                ForEach(catalog["plugins"].object.keys.filter { searchText.isEmpty || $0.localizedCaseInsensitiveContains(searchText) || catalog["plugins"][$0]["description"].string.localizedCaseInsensitiveContains(searchText) }.sorted(), id: \.self) { key in
                    VStack(alignment: .leading) { Text(key).font(.headline); Text(catalog["plugins"][key]["description"].string).font(.caption) }
                }
            }
        }.hcGroupedListStyle().searchable(text: $searchText, prompt: "搜索插件").navigationTitle("插件市场").task {
            await store.loadCapabilitiesIfNeeded()
            if let client = store.apiClient { catalog = await store.managementValue(key: "pluginsManage") { try await client.pluginCatalog() } ?? .null }
        }
    }
}

private enum ChannelsTab: String, CaseIterable, Identifiable {
    case accounts = "accounts"
    case bindings = "bindings"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .accounts: return "渠道账号"
        case .bindings: return "会话绑定"
        }
    }
}

struct ChannelsFeatureView: View {
    @Environment(AppStore.self) private var store
    @State private var activeTab: ChannelsTab = .accounts
    @State private var adding = false
    @State private var searchText = ""
    @State private var bindingsActingJid: String?
    @State private var bindingsLocalError: String?
    @State private var targetPickerGroup: AvailableImGroup?
    @State private var teamModeTarget: ChannelBindingTeamModeTarget?
    @State private var deletingGroup: AvailableImGroup?

    var body: some View {
        List {
            Section {
                Picker("视图", selection: $activeTab) {
                    ForEach(ChannelsTab.allCases) { tab in
                        Text(tab.title).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
            }
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))

            if activeTab == .accounts {
                accountsContent
            } else {
                ChannelBindingsSectionContent(
                    searchText: searchText,
                    actingJid: $bindingsActingJid,
                    localError: $bindingsLocalError,
                    targetPickerGroup: $targetPickerGroup,
                    teamModeTarget: $teamModeTarget,
                    deletingGroup: $deletingGroup
                )
            }
        }
        .hcGroupedListStyle()
        .searchable(
            text: $searchText,
            prompt: activeTab == .accounts ? "搜索 IM / 飞书渠道账号" : "搜索群名称、账号或绑定目标"
        )
        .navigationTitle("飞书与 IM 渠道")
        .toolbar {
            if activeTab == .accounts && store.canManageCapabilities {
                Button("新建渠道账号", systemImage: "plus") { adding = true }
                    .frame(minHeight: 44)
            }
        }
        .sheet(isPresented: $adding, onDismiss: {
            Task {
                await store.loadCapabilitiesIfNeeded(force: true)
                await store.refreshImGroups()
            }
        }) {
            ChannelAccountEditor().id(store.systemIdentityGeneration)
        }
        .sheet(item: $targetPickerGroup) { group in
            ChannelBindingTargetPickerSheet(group: group).id(store.systemIdentityGeneration)
        }
        .sheet(item: $teamModeTarget) { target in
            TeamModeSheet(
                workspaceJid: target.workspaceJid,
                channelJid: target.group.jid,
                channelName: target.group.name
            )
            .id(store.systemIdentityGeneration)
        }
        .confirmationDialog(
            "删除失效的 IM 聊天记录？",
            isPresented: Binding(
                get: { deletingGroup != nil },
                set: { if !$0 { deletingGroup = nil } }
            ),
            titleVisibility: .visible,
            presenting: deletingGroup
        ) { group in
            Button("删除记录", role: .destructive) {
                deletingGroup = nil
                Task { await deleteImGroupRecord(group) }
            }
            Button("取消", role: .cancel) { deletingGroup = nil }
        } message: { group in
            Text("将从本地列表中移除「\(group.name)」及其绑定关系（不会解散飞书/IM 原始群聊）。")
        }
        .task {
            await store.loadCapabilitiesIfNeeded()
            if activeTab == .bindings {
                await store.refreshImGroups()
            }
        }
        .onChange(of: activeTab) { _, next in
            if next == .bindings {
                Task { await store.refreshImGroups() }
            } else {
                targetPickerGroup = nil
                teamModeTarget = nil
                deletingGroup = nil
            }
        }
        .onChange(of: store.systemIdentityGeneration) { _, _ in
            targetPickerGroup = nil
            teamModeTarget = nil
            deletingGroup = nil
            bindingsActingJid = nil
            bindingsLocalError = nil
        }
        .refreshable {
            await store.loadCapabilitiesIfNeeded(force: true)
            if activeTab == .bindings {
                await store.refreshImGroups()
            }
        }
    }

    private func deleteImGroupRecord(_ group: AvailableImGroup) async {
        bindingsLocalError = nil
        bindingsActingJid = group.jid
        defer { bindingsActingJid = nil }
        do {
            try await store.deleteImGroupRecord(imJid: group.jid)
        } catch {
            bindingsLocalError = error.localizedDescription
        }
    }

    @ViewBuilder
    private var accountsContent: some View {
        DomainLoadErrorRow(keys: ["channels"])
        if !store.canManageCapabilities { PermissionNotice() }

        if store.canManageCapabilities {
            Section {
                Button {
                    adding = true
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "qrcode.viewfinder")
                            .font(.title3)
                            .foregroundStyle(.blue)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("一键扫码创建飞书智能体")
                                .font(.subheadline.weight(.semibold))
                            Text("支持飞书（中国大陆）与 Lark 国际版，扫码自动接入机器人")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 2)
                }
                .accessibilityIdentifier("feishu-one-click-banner")
            }
        }

        let filtered = store.channelAccounts.filter {
            searchText.isEmpty
                || $0.name.localizedCaseInsensitiveContains(searchText)
                || $0.provider.localizedCaseInsensitiveContains(searchText)
                || ImBindingPolicy.channelDisplayName($0.provider).localizedCaseInsensitiveContains(searchText)
        }

        Section("已接入账号（\(filtered.count)）") {
            if filtered.isEmpty {
                Text("暂无 IM 渠道账号，点击上方「一键扫码创建飞书智能体」或右上角「+」新建。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(filtered) { item in
                NavigationLink {
                    ChannelAccountDetail(item: item).id(store.systemIdentityGeneration)
                } label: {
                    HStack(spacing: 10) {
                        Circle()
                            .fill(accountStatusColor(item.effectiveStatus))
                            .frame(width: 9, height: 9)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(item.name)
                                    .font(.subheadline.weight(.medium))
                                if item.isDefault == true {
                                    Text("默认")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.blue)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Capsule().fill(Color.blue.opacity(0.14)))
                                }
                                if item.provider == "feishu" && item.feishuBrand == .lark {
                                    Text("Lark")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.indigo)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Capsule().fill(Color.indigo.opacity(0.14)))
                                }
                            }
                            Text("\(ImBindingPolicy.channelDisplayName(item.provider)) · \(accountStatusLabel(item.effectiveStatus)) · \(item.enabled ? "已启用" : "已停用")")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if let err = item.lastError, !err.isEmpty {
                                Text(err)
                                    .font(.caption2)
                                    .foregroundStyle(.red)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
                .frame(minHeight: 44)
                .accessibilityIdentifier("channel-account-\(item.id)")
            }
        }
    }

    private func accountStatusColor(_ status: String) -> Color {
        switch status.lowercased() {
        case "connected": return .green
        case "connecting", "reconnecting": return .orange
        case "error": return .red
        default: return .secondary
        }
    }

    private func accountStatusLabel(_ status: String) -> String {
        switch status.lowercased() {
        case "connected": return "已连接"
        case "connecting": return "连接中"
        case "reconnecting": return "重连中"
        case "disconnected": return "未连接"
        case "disabled": return "已停用"
        case "error": return "异常"
        default: return status
        }
    }
}
