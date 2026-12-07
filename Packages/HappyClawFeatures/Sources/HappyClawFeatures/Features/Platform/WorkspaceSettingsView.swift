import SwiftUI
import HappyClawKit
import HappyClawCore

struct WorkspaceSettingsView: View {
    @Environment(AppStore.self) private var store
    let workspace: WorkspaceGroup
    @State private var env: [SecretEntry] = []
    @State private var loadedEnv = false
    @State private var mode = "inherit"
    @State private var selected: Set<String> = []
    @State private var servers: [ManagedMCP] = []
    @State private var topicBindingTarget: HCImBindingTarget?
    var body: some View {
        Form {
            Text(workspace.name).font(.headline)
            Section("工作区能力") {
                NavigationLink("工作区 Skills") { SkillsFeatureView(workspace: workspace.jid).id(store.systemIdentityGeneration) }
                NavigationLink("工作区 MCP 服务器") { McpServersFeatureView(workspace: workspace.jid).id(store.systemIdentityGeneration) }
                if workspace.readOnly != true {
                    Button {
                        topicBindingTarget = .workspace(workspaceJid: workspace.jid, workspaceName: workspace.name)
                    } label: {
                        Label("绑定飞书 / IM 话题群", systemImage: "paperplane")
                    }
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("workspace-settings-im-topic-binding")
                }
                if workspace.readOnly == true || !store.canManageCapabilities { PermissionNotice(text: "此工作区只读") }
            }
            Section("全局 MCP 选择") {
                ManagementError(key: "workspaceMCP")
                Picker("继承模式", selection: $mode) { Text("继承").tag("inherit"); Text("自定义").tag("custom") }
                if mode == "custom" {
                    ForEach(servers, id: \.sourceKey) { server in
                        Toggle(server.sourceKey, isOn: Binding(get: { selected.contains(server.sourceKey) }, set: { enabled in
                            if enabled { selected.insert(server.sourceKey) } else { selected.remove(server.sourceKey) }
                        })).frame(minHeight: 44)
                    }
                }
                Button("保存 MCP 选择") { Task {
                    if await store.managementAction(key: "workspaceMCP", operation: { try await $0.saveWorkspaceMCPSelection(jid: workspace.jid, mode: mode, ids: selected.sorted()) }) { store.showToast("工作区 MCP 选择已保存") }
                } }.frame(minHeight: 44).disabled(workspace.readOnly == true || !store.canManageCapabilities)
            }
            if store.canManageEnvironment(workspace) {
                Section("环境变量") {
                    ManagementError(key: "workspaceEnv")
                    Text("自定义变量值默认遮罩。保存会替换全部自定义变量，并使运行环境重新加载。服务商专用密钥继续保留。") .font(.caption)
                    NavigationLink("服务商环境配置") { WorkspaceProviderEnvironmentView(workspace: workspace).id(store.systemIdentityGeneration) }
                    Button("重新加载环境变量") { Task { await loadEnv() } }.frame(minHeight: 44)
                }
                if loadedEnv {
                    SecretEntriesEditor(entries: $env, title: "环境变量")
                    Button("保存环境变量") { Task {
                        do {
                            let values = try ManagementLogic.secretValues(env, environment: true)
                            if await store.managementAction(key: "workspaceEnv", operation: { try await $0.saveWorkspaceEnvironment(jid: workspace.jid, values: values) }) { store.showToast("环境变量已保存") }
                        } catch { store.domainErrors["workspaceEnv"] = error.localizedDescription }
                    } }.frame(minHeight: 44).disabled(store.workflowBusyKeys.contains("workspaceEnv"))
                }
            } else { PermissionNotice(text: "环境变量仅工作区所有者且具有环境管理权限，或管理员可管理") }
        }.navigationTitle("工作区设置")
        .sheet(item: $topicBindingTarget) { target in
            ImBindingSheet(target: target).id(store.systemIdentityGeneration)
        }
        .onChange(of: store.systemIdentityGeneration) { _, _ in
            topicBindingTarget = nil
        }
        .task { await load(); if store.canManageEnvironment(workspace) { await loadEnv() } }
        .onDisappear { env = []; loadedEnv = false }
    }
    private func load() async {
        guard !store.isDemoMode, let client = store.apiClient else { return }
        let generation = store.systemIdentityGeneration
        if let value = await store.managementValue(key: "workspaceMCP", operation: { try await client.workspaceMCPSelection(jid: workspace.jid) }) {
            mode = value["mcp_mode"].string; selected = Set(value["selected_mcps"].array.map(\.string))
        }
        guard store.isCurrentGeneration(generation) else { return }
        if let value = await store.managementValue(key: "workspaceMCP", operation: { try await client.managedMCPServers() }) { servers = value }
    }
    private func loadEnv() async {
        guard !store.isDemoMode, let client = store.apiClient else { store.domainErrors["workspaceEnv"] = "Demo 不支持修改真实环境变量"; return }
        if let value = await store.managementValue(key: "workspaceEnv", operation: { try await client.workspaceEnvironment(jid: workspace.jid) }) {
            env = value["customEnv"].object.sorted { $0.key < $1.key }.map { SecretEntry(key: $0.key, value: $0.value.string) }; loadedEnv = true
        }
    }
}

private struct WorkspaceProviderEnvironmentView: View {
    @Environment(AppStore.self) private var store
    let workspace: WorkspaceGroup
    @State private var current: HCJSON = .null
    @State private var replacements: [String: String] = [:]
    @State private var selected: Set<String> = []
    private let fields = ["anthropicBaseUrl", "anthropicAuthToken", "anthropicApiKey", "claudeCodeOauthToken", "anthropicModel"]
    var body: some View {
        Form {
            ManagementError(key: "workspaceProviderEnv")
            Text("仅更新选中的字段，未选中的密钥继续保留。选中并留空会清除该覆盖配置。修改会重新加载工作区运行环境。") .font(.caption)
            ForEach(fields, id: \.self) { key in
                Section(label(key)) {
                    if key == "anthropicBaseUrl" || key == "anthropicModel" { Text("当前：\(current[key].string)") }
                    else { Text("当前：\(current[key + "Masked"].string.isEmpty ? "未配置" : "••••••")") }
                    Toggle("替换\(label(key))", isOn: Binding(get: { selected.contains(key) }, set: { if $0 { selected.insert(key) } else { selected.remove(key) } })).frame(minHeight: 44)
                    if selected.contains(key) { SecureField("新值（留空清除）", text: Binding(get: { replacements[key] ?? "" }, set: { replacements[key] = $0 })).autocorrectionDisabled() }
                }
            }
            Button("保存服务商环境配置") { Task {
                let fields = Dictionary(selected.map { ($0, replacements[$0] ?? "") }, uniquingKeysWith: { _, latest in latest })
                if await store.managementAction(key: "workspaceProviderEnv", operation: { try await $0.saveWorkspaceProviderEnvironment(jid: workspace.jid, fields: fields) }) {
                    selected = []; replacements = [:]; store.showToast("服务商环境配置已保存"); await reload()
                }
            } }.frame(minHeight: 44).disabled(selected.isEmpty || store.workflowBusyKeys.contains("workspaceProviderEnv"))
        }.navigationTitle("服务商环境配置").task { await reload() }.onDisappear { replacements = [:] }
    }
    private func label(_ key: String) -> String {
        switch key {
        case "anthropicBaseUrl": "API 地址"
        case "anthropicAuthToken": "认证令牌"
        case "anthropicApiKey": "API 密钥"
        case "claudeCodeOauthToken": "Claude OAuth 令牌"
        default: "默认模型"
        }
    }
    private func reload() async {
        guard let client = store.apiClient else { return }
        if let value = await store.managementValue(key: "workspaceProviderEnv", operation: { try await client.workspaceEnvironment(jid: workspace.jid) }) { current = value }
    }
}
