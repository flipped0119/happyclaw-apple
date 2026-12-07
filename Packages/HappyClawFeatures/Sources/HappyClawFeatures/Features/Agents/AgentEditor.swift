import SwiftUI
import HappyClawKit

struct AgentEditor: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let profile: AgentProfile?
    @State private var draft: AgentProfileDraft
    @State private var context: HCJSON = .null
    @State private var description = ""
    @State private var suggestion: HCJSON?
    init(profile: AgentProfile? = nil) {
        self.profile = profile; _draft = State(initialValue: AgentProfileDraft(profile: profile))
    }
    var body: some View {
        NavigationStack {
            Form {
                ManagementError(key: "agentEdit")
                ManagementError(key: "agentModels")
                Section("基本资料") {
                    TextField("名称", text: $draft.name)
                    TextField("头像表情", text: $draft.avatar_emoji)
                    TextField("头像颜色 #RRGGBB（可选）", text: $draft.avatar_color)
                    Picker("提示词模式", selection: $draft.prompt_mode) { Text("追加默认规则").tag("append"); Text("替换默认规则").tag("replace") }
                    Picker("模型连接", selection: Binding(get: { draft.model_config_id ?? "" }, set: { draft.model_config_id = $0.isEmpty ? nil : $0; draft.model = nil })) {
                        Text("跟随默认模型").tag("")
                        if let id = draft.model_config_id, !context["model_configs"].array.contains(where: { $0["id"].string == id }) { Text("当前连接（\(id)）").tag(id) }
                        ForEach(context["model_configs"].array, id: \.self) { config in
                            Text(config["name"].string + (config["usable"].bool ? "" : "（不可用）")).tag(config["id"].string)
                        }
                    }
                    modelField
                }
                Section("运行策略") {
                    Picker("上下文来源", selection: policyBinding("context", "source", fallback: "managed")) {
                        Text("托管上下文").tag("managed")
                        if store.currentUser?.role == "admin" || store.isDemoMode { Text("宿主 Claude").tag("host_claude") }
                    }
                    Picker("推理强度", selection: policyBinding("reasoning", "effort", fallback: "inherit")) {
                        ForEach(AgentEditorChoices.efforts, id: \.self) { Text(AgentEditorChoices.effortLabel($0)).tag($0) }
                    }
                    Picker("Skill 策略", selection: policyBinding("skills", "mode", fallback: "inherit")) {
                        Text("继承").tag("inherit"); Text("自定义").tag("custom"); Text("停用").tag("disabled")
                    }
                    if policyValue("skills", "mode", fallback: "inherit") == "custom" {
                        capabilityList(
                            section: "skills",
                            options: AgentEditorChoices.skillOptions(store.skills),
                            emptyText: "还没有可选的用户 Skill，可在「能力」里安装后再选择。"
                        )
                    }
                    Picker("MCP 策略", selection: policyBinding("mcp", "mode", fallback: "inherit")) {
                        Text("继承").tag("inherit"); Text("自定义").tag("custom"); Text("停用").tag("disabled")
                    }
                    if policyValue("mcp", "mode", fallback: "inherit") == "custom" {
                        capabilityList(
                            section: "mcp",
                            options: AgentEditorChoices.mcpOptions(store.mcpServers),
                            emptyText: "还没有可选的 MCP 服务器，可在「能力」里添加后再选择。"
                        )
                    }
                    Text("未修改的运行策略保留服务端配置；模型与运行权限由服务器再次校验。").font(.caption)
                }
                prompt("IDENTITY · 身份职责", text: $draft.identity_prompt)
                prompt("SOUL · 原则风格", text: $draft.soul_prompt)
                prompt("AGENTS · 执行流程", text: $draft.agents_prompt)
                prompt("TOOLS · 工具策略", text: $draft.tools_prompt)
                Section("AI 辅助") {
                    TextField("描述需求或优化方向", text: $description, axis: .vertical)
                    Button(profile == nil ? "用 AI 生成提示词" : "用 AI 优化提示词") {
                        Task {
                            guard let client = store.apiClient else { return }
                            suggestion = await store.managementValue(key: "agentAI") {
                                if let profile { return try await client.refineAgentPrompts(id: profile.id, message: description, draft: draft) }
                                return try await client.generateAgentPrompts(description: description)
                            }
                        }
                    }.frame(minHeight: 44).disabled(store.isDemoMode || description.isEmpty || store.workflowBusyKeys.contains("agentAI"))
                    if store.isDemoMode { PermissionNotice(text: "Demo 中请手动编辑提示词") }
                    ManagementError(key: "agentAI")
                    if let suggestion {
                        Text("AI 建议（应用后仍需保存）").font(.headline)
                        Text(suggestion["reply"].string)
                        ForEach(["identity_prompt", "soul_prompt", "agents_prompt", "tools_prompt"], id: \.self) { key in
                            Text(suggestion[key].string).textSelection(.enabled)
                        }
                        Button("将建议应用到草稿") { draft.applyPrompts(suggestion); self.suggestion = nil }.frame(minHeight: 44)
                    }
                }
            }
            .navigationTitle(profile == nil ? "新建智能体" : "编辑智能体")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() }.frame(minHeight: 44) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { Task { if await store.saveAgent(draft, editing: profile) { dismiss() } } }.frame(minHeight: 44)
                        .disabled(store.workflowBusyKeys.contains("agentEdit") || !store.canManageCapabilities)
                }
            }
            .task {
                // The custom Skill/MCP pickers list the real catalogs instead of
                // asking for hand-typed IDs, so make sure they are loaded.
                async let capabilities: Void = store.loadCapabilitiesIfNeeded()
                if let client = store.apiClient { context = await store.managementValue(key: "agentModels") { try await client.agentManagementContext() } ?? .null }
                await capabilities
            }
        }
    }
    private func policyValue(_ section: String, _ key: String, fallback: String) -> String {
        let value = (draft.runtime_policy ?? profile?.runtimePolicy ?? .null)[section][key].string
        return value.isEmpty ? fallback : value
    }
    private func setPolicy(_ section: String, _ key: String, _ value: HCJSON) {
        var policy = (draft.runtime_policy ?? profile?.runtimePolicy ?? .object([:])).object
        var fields = policy[section]?.object ?? [:]; fields[key] = value
        policy[section] = .object(fields); draft.runtime_policy = .object(policy)
    }
    private func policyBinding(_ section: String, _ key: String, fallback: String) -> Binding<String> {
        Binding(get: { policyValue(section, key, fallback: fallback) }, set: { setPolicy(section, key, .string($0)) })
    }
    private func policyIDs(_ section: String) -> [String] {
        (draft.runtime_policy ?? profile?.runtimePolicy ?? .null)[section]["ids"].array.map(\.string).filter { !$0.isEmpty }
    }
    /// Models the selected connection offers; empty when it lists none.
    private var connectionModels: [AgentEditorChoices.Option] {
        AgentEditorChoices.models(forConnection: draft.model_config_id, context: context)
    }
    @ViewBuilder private var modelField: some View {
        let models = connectionModels
        if draft.model_config_id != nil, !models.isEmpty {
            Picker("模型", selection: Binding(get: { draft.model ?? "" }, set: { draft.model = $0.isEmpty ? nil : $0 })) {
                Text("连接默认模型").tag("")
                if let current = draft.model, !current.isEmpty, !models.contains(where: { $0.id == current }) {
                    Text("当前模型（\(current)）").tag(current)
                }
                ForEach(models) { Text($0.label).tag($0.id) }
            }
        } else {
            TextField("模型 ID（留空使用连接默认）", text: Binding(get: { draft.model ?? "" }, set: { draft.model = $0.isEmpty ? nil : $0 }))
        }
    }
    @ViewBuilder private func capabilityList(section: String, options: [AgentEditorChoices.Option], emptyText: String) -> some View {
        let selected = policyIDs(section)
        let rows = AgentEditorChoices.rows(options: options, selected: selected)
        if rows.isEmpty {
            Text(emptyText).font(.caption).foregroundStyle(.secondary)
        }
        ForEach(rows) { option in
            Toggle(isOn: Binding(
                get: { selected.contains(option.id) },
                set: { setPolicy(section, "ids", .array(AgentEditorChoices.toggled(option.id, on: $0, in: policyIDs(section)).map { .string($0) })) }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(option.label)
                    if let detail = option.detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
                }
            }
        }
    }
    private func prompt(_ title: String, text: Binding<String>) -> some View {
        Section(title) { TextEditor(text: text).frame(minHeight: 140).accessibilityLabel(title) }
    }
}

/// Choices for the Agent editor's pickers, kept pure for tests.
enum AgentEditorChoices {
    struct Option: Identifiable, Hashable {
        let id: String
        let label: String
        let detail: String?
    }

    static let efforts = ["inherit", "low", "medium", "high", "xhigh", "max"]

    static func effortLabel(_ value: String) -> String {
        value == "inherit" ? "跟随默认" : ModelEffortLabels.display(for: value)
    }

    /// The models `GET /api/agent-profiles` lists for one connection.
    static func models(forConnection id: String?, context: HCJSON) -> [Option] {
        guard let id, !id.isEmpty,
              let config = context["model_configs"].array.first(where: { $0["id"].string == id }) else { return [] }
        var seen = Set<String>()
        return config["models"].array.compactMap { entry in
            let modelID = entry["id"].string
            guard !modelID.isEmpty, seen.insert(modelID).inserted else { return nil }
            let name = entry["displayName"].string
            return Option(id: modelID, label: name.isEmpty || name == modelID ? modelID : "\(name)（\(modelID)）", detail: nil)
        }
    }

    /// Only the user's own Skills can be selected by a runtime policy.
    static func skillOptions(_ skills: [SkillItem]) -> [Option] {
        skills.filter { ($0.source ?? "user") == "user" }.map {
            Option(id: $0.id, label: $0.name, detail: $0.name == $0.id ? nil : $0.id)
        }
    }

    static func mcpOptions(_ servers: [McpServerItem]) -> [Option] {
        servers.map { server in
            let reference = server.policyReference
            let scope = reference.hasPrefix("system:") ? "系统" : "我的"
            return Option(id: reference, label: server.name, detail: "\(scope) · \(server.id)")
        }
    }

    /// Catalog options plus any selected ID the catalog no longer has, so it
    /// stays visible and can be turned off.
    static func rows(options: [Option], selected: [String]) -> [Option] {
        let known = Set(options.map(\.id))
        let missing = selected.filter { !known.contains($0) }.map { Option(id: $0, label: $0, detail: "已不可用") }
        return options + missing
    }

    static func toggled(_ id: String, on: Bool, in ids: [String]) -> [String] {
        var result = ids.filter { $0 != id }
        if on { result.append(id) }
        return result
    }
}
