import SwiftUI
import HappyClawCore
import HappyClawKit

struct MCPEditor: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let server: ManagedMCP?
    let workspace: String?
    @State private var id: String
    @State private var type: String
    @State private var source: String
    @State private var command: String
    @State private var arguments: String
    @State private var url: String
    @State private var description: String
    @State private var env: [SecretEntry] = []
    @State private var headers: [SecretEntry] = []
    @State private var replaceEnv = false
    @State private var replaceHeaders = false
    init(server: ManagedMCP? = nil, workspace: String? = nil) {
        self.server = server; self.workspace = workspace
        _id = State(initialValue: server?.id ?? "")
        _type = State(initialValue: server?.type ?? "stdio")
        _source = State(initialValue: server?.source ?? "user")
        _command = State(initialValue: server?.command ?? "")
        _arguments = State(initialValue: server?.args?.joined(separator: "\n") ?? "")
        _url = State(initialValue: server?.url ?? "")
        _description = State(initialValue: server?.description ?? "")
    }
    var body: some View {
        NavigationStack {
            Form {
                ManagementError(key: "mcpManage")
                Section("连接") {
                    TextField("服务器 ID", text: $id).disabled(server != nil).autocorrectionDisabled()
                    Picker("传输类型", selection: $type) { Text("标准输入输出").tag("stdio"); Text("HTTP").tag("http"); Text("SSE").tag("sse") }.disabled(server != nil)
                    if workspace == nil {
                        Picker("配置范围", selection: $source) { Text("个人").tag("user"); if store.currentUser?.role == "admin" { Text("系统").tag("system") } }.disabled(server != nil)
                    }
                    TextField("描述", text: $description)
                    if type == "stdio" {
                        TextField("命令", text: $command).autocorrectionDisabled()
                        Text("参数（每行一个参数）").font(.caption)
                        TextEditor(text: $arguments).frame(minHeight: 80).accessibilityLabel("命令参数，每行一个")
                    } else { TextField("服务 URL", text: $url).autocorrectionDisabled() }
                }
                if let server {
                    Section("已有敏感字段") {
                        ForEach((server.envKeys ?? Array(server.env?.keys ?? Dictionary<String, String>().keys)).sorted(), id: \.self) { Text("\($0)：••••••") }
                        ForEach((server.headerKeys ?? Array(server.headers?.keys ?? Dictionary<String, String>().keys)).sorted(), id: \.self) { Text("\($0)：••••••") }
                        Text("密钥仅显示名称。保持下方开关关闭会保留原值；开启后用填写的全部字段替换，空列表表示清空。")
                    }
                }
                Toggle("替换环境变量", isOn: $replaceEnv).frame(minHeight: 44)
                if replaceEnv { SecretEntriesEditor(entries: $env, title: "环境变量") }
                if type != "stdio" {
                    Toggle("替换 HTTP Headers", isOn: $replaceHeaders).frame(minHeight: 44)
                    if replaceHeaders { SecretEntriesEditor(entries: $headers, title: "Headers") }
                }
            }.navigationTitle(server == nil ? "新增 MCP" : "编辑 MCP")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() }.frame(minHeight: 44) }
                ToolbarItem(placement: .confirmationAction) { Button("保存") { Task { await save() } }.frame(minHeight: 44).disabled(store.workflowBusyKeys.contains("mcpManage")) }
            }
        }
    }
    private func save() async {
        do {
            guard id.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil, id != "happyclaw" else { throw ManagementLogic.ValidationError("ID 仅支持字母、数字、下划线和连字符，不能为 happyclaw") }
            guard type == "stdio" ? !command.isEmpty : URL(string: url)?.host != nil else { throw ManagementLogic.ValidationError("请填写有效命令或服务 URL") }
            var fields: [String: HCJSON] = ["id": .string(id), "type": .string(type), "scope": .string(source), "description": .string(description)]
            if type == "stdio" { fields["command"] = .string(command); fields["args"] = .array(arguments.split(separator: "\n").map { .string(String($0)) }) }
            else { fields["url"] = .string(url) }
            if replaceEnv { fields["env"] = .strings(try ManagementLogic.secretValues(env, environment: true)) }
            if replaceHeaders { fields["headers"] = .strings(try ManagementLogic.secretValues(headers)) }
            let body = HCJSON.object(fields)
            if await store.managementAction(key: "mcpManage", operation: { try await $0.saveMCP(body, id: server?.id, source: source, workspace: workspace) }) { dismiss() }
        } catch { store.domainErrors["mcpManage"] = error.localizedDescription }
    }
}
