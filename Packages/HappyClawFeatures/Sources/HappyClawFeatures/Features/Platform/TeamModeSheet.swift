import SwiftUI
import HappyClawKit

struct TeamModeSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    let workspaceJid: String
    let channelJid: String
    let channelName: String

    @State private var mount: TeamMountView?
    @State private var draft = TeamSettings()
    @State private var isLoading = true
    @State private var loadFailed = false
    @State private var isSaving = false
    @State private var errorMessage: String?
    @State private var confirmingDisable = false

    private var wasOriginallyEnabled: Bool {
        mount?.settings.enabled ?? false
    }

    private var canToggleEnabled: Bool {
        TeamModeFormPolicy.canToggleEnabled(
            mount: mount,
            loadFailed: loadFailed,
            draftEnabled: draft.enabled
        )
    }

    private var canSave: Bool {
        TeamModeFormPolicy.canSave(
            mount: mount,
            loadFailed: loadFailed,
            isLoading: isLoading,
            isSaving: isSaving,
            draft: draft
        )
    }

    var body: some View {
        NavigationStack {
            Form {
                if let errorMessage, !errorMessage.isEmpty {
                    Section {
                        Text(errorMessage)
                            .font(.callout)
                            .foregroundStyle(.red)
                    }
                }

                if isLoading {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("正在加载团队模式配置…")
                                .foregroundStyle(.secondary)
                        }
                    }
                } else if loadFailed || mount == nil {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("无法读取当前群聊的团队模式配置，为避免覆盖已有规则已暂停编辑。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Button {
                                Task { await load() }
                            } label: {
                                Label("重新加载", systemImage: "arrow.clockwise")
                            }
                            .accessibilityIdentifier("team-mode-retry-button")
                        }
                        .padding(.vertical, 4)
                    }
                } else if let mount {
                    if !mount.eligible {
                        Section {
                            VStack(alignment: .leading, spacing: 6) {
                                Label(
                                    mount.ineligibleReason ?? "该群当前不满足开启团队模式的条件。",
                                    systemImage: "exclamationmark.triangle.fill"
                                )
                                .foregroundStyle(.orange)
                                if mount.settings.enabled {
                                    Text("当前团队模式仍处于开启状态，你可以将其关闭并保存以恢复普通会话绑定。")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }

                    Section("总开关") {
                        Toggle(
                            "开启飞书群团队模式",
                            isOn: Binding(
                                get: { draft.enabled },
                                set: { next in
                                    if !next && wasOriginallyEnabled {
                                        confirmingDisable = true
                                    } else {
                                        draft.enabled = next
                                    }
                                }
                            )
                        )
                        .disabled(!canToggleEnabled)
                        .accessibilityIdentifier("team-mode-enable-toggle")

                        Text("开启后，HappyClaw 会在群内按准入策略识别任务、自动分流至独立只读/执行工作项，避免多人消息互相干扰。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if draft.enabled || wasOriginallyEnabled {
                        Section("消息准入策略") {
                            Picker("名单内、没 @", selection: $draft.admission.listedUnaddressed) {
                                Text(TeamAdmissionOutcome.inferred.label).tag(TeamAdmissionOutcome.inferred)
                                Text(TeamAdmissionOutcome.ignore.label).tag(TeamAdmissionOutcome.ignore)
                            }
                            Picker("名单外、@ 了", selection: $draft.admission.unlistedAddressed) {
                                Text(TeamAdmissionOutcome.explicit.label).tag(TeamAdmissionOutcome.explicit)
                                Text(TeamAdmissionOutcome.inferred.label).tag(TeamAdmissionOutcome.inferred)
                                Text(TeamAdmissionOutcome.ignore.label).tag(TeamAdmissionOutcome.ignore)
                            }
                            Picker("名单外、没 @", selection: $draft.admission.unlistedUnaddressed) {
                                Text(TeamAdmissionOutcome.inferred.label).tag(TeamAdmissionOutcome.inferred)
                                Text(TeamAdmissionOutcome.ignore.label).tag(TeamAdmissionOutcome.ignore)
                            }
                        }

                        Section("候选消息处理模式") {
                            Picker("接单模式", selection: $draft.acceptMode) {
                                ForEach(TeamAcceptMode.allCases) { mode in
                                    Text(mode.label).tag(mode)
                                }
                            }
                            .pickerStyle(.segmented)

                            Text(draft.acceptMode.description)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        Section {
                            if draft.rules.isEmpty {
                                Text("暂未配置主动处理规则。你可以添加规则来告诉路由器哪些群聊消息值得自动接单。")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                ForEach($draft.rules) { $rule in
                                    VStack(alignment: .leading, spacing: 8) {
                                        HStack {
                                            TextField("规则名称（≤60 字）", text: $rule.name)
                                                .font(.subheadline.weight(.medium))
                                            Toggle("", isOn: $rule.enabled)
                                                .labelsHidden()
                                        }
                                        TextField("触发条件与处理说明（≤2000 字）", text: $rule.instruction, axis: .vertical)
                                            .lineLimit(2...5)
                                            .font(.caption)
                                        HStack {
                                            Spacer()
                                            Button(role: .destructive) {
                                                let targetId = rule.id
                                                draft.rules.removeAll { $0.id == targetId }
                                            } label: {
                                                Label("删除规则", systemImage: "trash")
                                                    .font(.caption)
                                            }
                                            .buttonStyle(.borderless)
                                        }
                                    }
                                    .padding(.vertical, 4)
                                }
                            }

                            Button {
                                draft.rules.append(TeamRule(name: "", instruction: "", enabled: true))
                            } label: {
                                Label("新增主动处理规则（\(draft.rules.count)/20）", systemImage: "plus.circle")
                            }
                            .disabled(draft.rules.count >= 20)
                            .accessibilityIdentifier("team-mode-add-rule")
                        } header: {
                            Text("主动处理规则")
                        }
                    }

                    if let problem = draft.validationProblem {
                        Section {
                            Text(problem)
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                }
            }
            .navigationTitle("团队模式 · \(channelName)")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                        .accessibilityIdentifier("team-mode-close-button")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSaving ? "保存中…" : "保存") {
                        Task { await save() }
                    }
                    .disabled(!canSave)
                    .accessibilityIdentifier("team-mode-save-button")
                }
            }
            .alert("关闭团队模式？", isPresented: $confirmingDisable) {
                Button("确认关闭", role: .destructive) {
                    draft.enabled = false
                }
                Button("保持开启", role: .cancel) {}
            } message: {
                Text("关闭后将恢复普通单会话绑定模式，不再自动将群聊消息分流为团队工作项。")
            }
            .task { await load() }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 540)
        #endif
    }

    private func load() async {
        isLoading = true
        loadFailed = false
        errorMessage = nil
        defer { isLoading = false }
        do {
            let mounts = try await store.fetchTeamMounts(workspaceJid: workspaceJid)
            if let matched = mounts.first(where: { $0.channelJid == channelJid }) {
                mount = matched
                draft = matched.settings
            } else {
                mount = TeamMountView(
                    channelJid: channelJid,
                    channelName: channelName,
                    eligible: false,
                    ineligibleReason: "未找到该飞书群的挂载记录，请确认该群已绑定到此工作区。"
                )
            }
        } catch {
            loadFailed = true
            mount = nil
            errorMessage = error.localizedDescription
        }
    }

    private func save() async {
        errorMessage = nil
        guard canSave else {
            if let problem = draft.validationProblem {
                errorMessage = problem
            }
            return
        }
        isSaving = true
        defer { isSaving = false }
        do {
            let saved = try await store.saveTeamMountSettings(
                workspaceJid: workspaceJid,
                channelJid: channelJid,
                settings: draft
            )
            mount = saved
            draft = saved.settings
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
