import SwiftUI
import HappyClawDesignSystem
import HappyClawKit

struct SessionCreationSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    @Environment(\.dismiss) private var dismiss
    let workspaceJid: String
    @State private var name = ""
    @State private var selectedModel = ""
    @State private var worktree = false
    private var workspace: WorkspaceGroup? { store.workspaces.first { $0.jid == workspaceJid } }
    private var models: [ModelOptionItem] { store.modelOptionsByWorkspace[workspaceJid] ?? [] }
    var body: some View {
        NavigationStack {
            Form {
                if let error = store.chatError { Text(error).foregroundStyle(.red) }
                DomainLoadErrorRow(keys: ["sessionModels"])
                VStack(alignment: .leading, spacing: 4) {
                    #if canImport(AppKit) && !targetEnvironment(macCatalyst)
                    LabeledContent("会话名称") {
                        TextField("会话名称", text: $name, prompt: Text("可选，最多 40 字"))
                            .labelsHidden()
                            .accessibilityHint("最多 \(SessionNameLimit.maxLength) 字")
                    }
                    #else
                    TextField("会话名称（可选，最多 40 字）", text: $name)
                        .accessibilityHint("最多 \(SessionNameLimit.maxLength) 字")
                    #endif
                    if let message = SessionNameLimit.overLimitMessage(for: name) {
                        Text(message).font(.caption).foregroundStyle(palette.danger)
                    } else if !name.isEmpty {
                        Text(SessionNameLimit.counter(for: name)).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Picker("模型", selection: $selectedModel) {
                    Text("跟随默认模型").tag("")
                    ForEach(models.filter { $0.usable && !$0.needsReauth }) { Text($0.displayName).tag($0.id) }
                }
                if workspace?.executionMode == "host", store.currentUser?.role == "admin" {
                    Toggle("创建独立 worktree", isOn: $worktree)
                    Text("适用于宿主机 Git 工作区；后端会检查仓库条件。").font(.caption).foregroundStyle(.secondary)
                }
            }
            .hcGroupedFormStyle()
            .disabled(store.isCreatingSession)
            .navigationTitle("新建会话")
            .toolbar {
                HCSheetClose { dismiss() }
                HCSheetConfirm(store.isCreatingSession ? "创建中…" : "创建", disabled: store.isCreatingSession || SessionNameLimit.overLimitMessage(for: name) != nil) {
                    let model = models.first { $0.id == selectedModel }
                    let preparedDraft = scene.selectedSessionId == nil ? scene.composerText : nil
                    let scope = store.taskScope
                    store.taskScope.spawn {
                        if let created = await store.createSession(in: workspaceJid, name: name, model: model, worktree: worktree),
                           scope.isActive {
                            await scene.selectSession(workspaceJid: workspaceJid, sessionId: created.id, switchToChat: true, loadContent: false)
                            if let preparedDraft { scene.composerText = preparedDraft }
                            dismiss()
                        }
                    }
                }
            }
            .task(id: workspaceJid) { await store.loadSessionCreationModels(workspaceJid: workspaceJid) }
        }
    }
}

/// 会话名称长度上限，与 `AppStore.renameSession` 的截断和服务端保持一致。
enum SessionNameLimit {
    static let maxLength = 40

    static func count(_ name: String) -> Int {
        name.trimmingCharacters(in: .whitespacesAndNewlines).count
    }

    static func counter(for name: String) -> String {
        "\(count(name))/\(maxLength) 字"
    }

    /// 超长时给出明确提示，而不是只把「创建」按钮置灰。
    static func overLimitMessage(for name: String) -> String? {
        let current = count(name)
        guard current > maxLength else { return nil }
        return "会话名称最多 \(maxLength) 字，当前 \(current) 字，请删掉 \(current - maxLength) 字"
    }

    /// 重命名弹窗里无法显示实时提示，输入时直接截到上限。
    static func clamped(_ name: String) -> String {
        name.count > maxLength ? String(name.prefix(maxLength)) : name
    }
}
