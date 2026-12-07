import SwiftUI
import HappyClawKit

/// Global panoramic view of all IM / Feishu bindings across all workspaces and sessions,
/// hosted inside the "会话绑定" tab of `ChannelsFeatureView`.
struct ChannelBindingsSectionContent: View {
    @Environment(AppStore.self) private var store

    let searchText: String

    @State private var channelFilter = "all"
    @State private var accountFilter = "all"
    @State private var actingJid: String?
    @State private var localError: String?
    @State private var targetPickerGroup: AvailableImGroup?
    @State private var teamModeTarget: (workspaceJid: String, group: AvailableImGroup)?
    @State private var deletingGroup: AvailableImGroup?

    private var availableChannels: [String] {
        let set = Set(store.imGroups.map { $0.channelType.lowercased() })
        return ["all"] + set.sorted()
    }

    private var availableAccounts: [(id: String, name: String)] {
        var map: [String: String] = [:]
        for g in store.imGroups {
            if let aid = g.accountId, !aid.isEmpty {
                map[aid] = g.accountName ?? aid
            }
        }
        return map.sorted { $0.value < $1.value }.map { ($0.key, $0.value) }
    }

    private var filteredGroups: [AvailableImGroup] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return store.imGroups.filter { group in
            if channelFilter != "all" && group.channelType.lowercased() != channelFilter {
                return false
            }
            if accountFilter != "all" && group.accountId != accountFilter {
                return false
            }
            if !query.isEmpty {
                let hay = "\(group.name) \(group.jid) \(group.channelType) \(group.accountName ?? "") \(group.boundTargetName ?? "") \(group.boundWorkspaceName ?? "")"
                if !hay.localizedCaseInsensitiveContains(query) { return false }
            }
            return true
        }
    }

    private var migrationGroups: [AvailableImGroup] {
        filteredGroups.filter { $0.hasPolicyMismatch }
    }

    private var workspaceBoundGroups: [AvailableImGroup] {
        filteredGroups.filter {
            !$0.hasPolicyMismatch
                && $0.conversationKind == .topic
                && $0.effectiveBoundWorkspaceJid != nil
        }
    }

    private var sessionBoundGroups: [AvailableImGroup] {
        filteredGroups.filter {
            !$0.hasPolicyMismatch
                && $0.effectiveBoundSessionId != nil
        }
    }

    private var unboundGroups: [AvailableImGroup] {
        filteredGroups.filter { !$0.isBound }
    }

    var body: some View {
        Group {
            if let localError, !localError.isEmpty {
                Section {
                    Text(localError)
                        .font(.callout)
                        .foregroundStyle(.red)
                }
            }

            DomainLoadErrorRow(keys: ["im_bindings"])

            Section {
                HStack(spacing: 10) {
                    Button {
                        Task { await syncImGroups() }
                    } label: {
                        if store.isSyncingImGroups {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("正在同步群组…")
                            }
                        } else {
                            Label("同步 IM 群组与聊天", systemImage: "arrow.triangle.2.circlepath")
                        }
                    }
                    .disabled(store.isSyncingImGroups)
                    .accessibilityIdentifier("im-bindings-sync-button")
                    Spacer()
                    Text("共 \(filteredGroups.count) 个")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if availableChannels.count > 2 {
                    Picker("渠道筛选", selection: $channelFilter) {
                        ForEach(availableChannels, id: \.self) { ch in
                            Text(ch == "all" ? "全部渠道" : ImBindingPolicy.channelDisplayName(ch)).tag(ch)
                        }
                    }
                }

                if availableAccounts.count > 1 {
                    Picker("Bot 账号", selection: $accountFilter) {
                        Text("全部账号").tag("all")
                        ForEach(availableAccounts, id: \.id) { acc in
                            Text(acc.name).tag(acc.id)
                        }
                    }
                }
            }

            if store.isLoadingImGroups && store.imGroups.isEmpty {
                Section {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("正在加载 IM 绑定列表…")
                            .foregroundStyle(.secondary)
                    }
                }
            } else if filteredGroups.isEmpty {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("暂无已发现的 IM / 飞书群组或私聊")
                            .font(.subheadline.weight(.medium))
                        Text("先创建并连接飞书/IM 机器人，把机器人拉入群聊后点击「同步 IM 群组与聊天」即可在此统一管理绑定。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }
            } else {
                if !migrationGroups.isEmpty {
                    Section("需要迁移（\(migrationGroups.count)）") {
                        ForEach(migrationGroups) { group in
                            bindingRow(group)
                        }
                    }
                }

                if !workspaceBoundGroups.isEmpty {
                    Section("工作区绑定 · 话题群（\(workspaceBoundGroups.count)）") {
                        ForEach(workspaceBoundGroups) { group in
                            bindingRow(group)
                        }
                    }
                }

                if !sessionBoundGroups.isEmpty {
                    Section("会话绑定（\(sessionBoundGroups.count)）") {
                        ForEach(sessionBoundGroups) { group in
                            bindingRow(group)
                        }
                    }
                }

                if !unboundGroups.isEmpty {
                    Section("未绑定（\(unboundGroups.count)）") {
                        ForEach(unboundGroups) { group in
                            bindingRow(group)
                        }
                    }
                }
            }
        }
        .sheet(item: $targetPickerGroup) { group in
            ChannelBindingTargetPickerSheet(group: group)
        }
        .sheet(
            isPresented: Binding(
                get: { teamModeTarget != nil },
                set: { if !$0 { teamModeTarget = nil } }
            )
        ) {
            if let target = teamModeTarget {
                TeamModeSheet(
                    workspaceJid: target.workspaceJid,
                    channelJid: target.group.jid,
                    channelName: target.group.name
                )
            }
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
                Task { await deleteRecord(group) }
            }
            Button("取消", role: .cancel) { deletingGroup = nil }
        } message: { group in
            Text("将从本地列表中移除「\(group.name)」及其绑定关系（不会解散飞书/IM 原始群聊）。")
        }
    }

    // MARK: - Row

    @ViewBuilder
    private func bindingRow(_ group: AvailableImGroup) -> some View {
        let isBusy = actingJid == group.jid
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(group.name)
                            .font(.subheadline.weight(.semibold))
                        Text(ImBindingPolicy.channelDisplayName(group.channelType))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(group.channelType.lowercased() == "feishu" ? .blue : .teal)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(
                                Capsule().fill((group.channelType.lowercased() == "feishu" ? Color.blue : Color.teal).opacity(0.14))
                            )
                        Text(group.conversationKind.displayName)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(Color.secondary.opacity(0.12)))
                    }

                    if let accountName = group.accountName, !accountName.isEmpty {
                        Text("Bot：\(accountName)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }

                    if group.conversationKind == .unknown {
                        Label(
                            ImBindingPolicy.unknownConversationKindHint,
                            systemImage: "questionmark.circle.fill"
                        )
                        .font(.caption2)
                        .foregroundStyle(.orange)
                    } else if group.hasPolicyMismatch {
                        Label(
                            group.conversationKind == .topic
                                ? "话题群应绑定到工作区，请重新绑定迁移"
                                : "私聊/普通群应绑定到具体会话，请重新绑定迁移",
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .font(.caption2)
                        .foregroundStyle(.orange)
                    } else if group.isBound {
                        let targetSummary = [group.boundWorkspaceName, group.boundTargetName]
                            .compactMap { $0 }
                            .filter { !$0.isEmpty }
                            .joined(separator: " / ")
                        Label(
                            targetSummary.isEmpty ? "已绑定" : "已绑定：\(targetSummary)",
                            systemImage: group.conversationKind == .topic ? "folder" : "bubble.left"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if isBusy {
                    ProgressView().controlSize(.small)
                }
            }

            if group.isBound && !group.hasPolicyMismatch && group.isBindable {
                let modes = ImBindingPolicy.availableActivationModes(for: group)
                Picker("触发方式", selection: Binding(
                    get: { group.resolvedActivationMode },
                    set: { mode in
                        Task { await updatePolicy(group: group, activationMode: mode, audienceMode: nil) }
                    }
                )) {
                    ForEach(modes) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .font(.caption)
                .disabled(isBusy)

                if ImBindingPolicy.supportsAudienceMode(group) {
                    Picker("响应范围", selection: Binding(
                        get: { group.resolvedAudienceMode },
                        set: { audience in
                            Task { await updatePolicy(group: group, activationMode: nil, audienceMode: audience) }
                        }
                    )) {
                        ForEach(ImAudienceMode.allCases) { audience in
                            Text(audience.label).tag(audience)
                        }
                    }
                    .font(.caption)
                    .disabled(isBusy)
                }
            }

            if group.senderAllowlistLocked {
                HStack(spacing: 8) {
                    Image(systemName: "lock.shield.fill")
                        .foregroundStyle(.orange)
                    Text("历史发送者白名单限制中")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("解除限制") {
                        Task { await unlockAllowlist(group) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(isBusy)
                    .accessibilityIdentifier("im-binding-unlock-\(group.jid)")
                }
            }

            // Action strip
            HStack(spacing: 8) {
                if group.isBindable {
                    Button {
                        targetPickerGroup = group
                    } label: {
                        Text(group.hasPolicyMismatch ? "迁移绑定" : (group.isBound ? "更改绑定" : "选择目标绑定"))
                            .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(isBusy)
                    .accessibilityIdentifier("im-binding-edit-\(group.jid)")
                }

                if ImBindingPolicy.canCarryTeamMode(group),
                   let wsJid = resolvedWorkspaceJid(for: group) {
                    Button {
                        teamModeTarget = (wsJid, group)
                    } label: {
                        Label("团队模式", systemImage: "person.3.sequence")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isBusy)
                    .accessibilityIdentifier("im-binding-team-\(group.jid)")
                }

                Spacer()

                if group.isBound {
                    Button("解绑", role: .destructive) {
                        Task { await unbind(group) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isBusy)
                    .accessibilityIdentifier("im-binding-unbind-\(group.jid)")
                } else {
                    Button(role: .destructive) {
                        deletingGroup = group
                    } label: {
                        Image(systemName: "trash")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isBusy)
                    .accessibilityLabel("删除失效聊天记录")
                    .accessibilityIdentifier("im-binding-delete-\(group.jid)")
                }
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: - Helpers & Actions

    private func resolvedWorkspaceJid(for group: AvailableImGroup) -> String? {
        if let ws = group.effectiveBoundWorkspaceJid { return ws }
        if let sid = group.effectiveBoundSessionId {
            return store.workspaceJid(forSessionId: sid)
        }
        return nil
    }

    private func syncImGroups() async {
        localError = nil
        do {
            _ = try await store.syncImGroups()
        } catch {
            localError = error.localizedDescription
        }
    }

    private func updatePolicy(
        group: AvailableImGroup,
        activationMode: ImActivationMode?,
        audienceMode: ImAudienceMode?
    ) async {
        localError = nil
        actingJid = group.jid
        defer { actingJid = nil }
        do {
            try await store.updateGlobalImBinding(
                imJid: group.jid,
                activationMode: activationMode,
                audienceMode: audienceMode
            )
        } catch {
            localError = error.localizedDescription
        }
    }

    private func unbind(_ group: AvailableImGroup) async {
        localError = nil
        actingJid = group.jid
        defer { actingJid = nil }
        do {
            try await store.updateGlobalImBinding(imJid: group.jid, unbind: true)
        } catch {
            localError = error.localizedDescription
        }
    }

    private func unlockAllowlist(_ group: AvailableImGroup) async {
        localError = nil
        actingJid = group.jid
        defer { actingJid = nil }
        do {
            try await store.resetImSenderAllowlist(imJid: group.jid)
        } catch {
            localError = error.localizedDescription
        }
    }

    private func deleteRecord(_ group: AvailableImGroup) async {
        localError = nil
        actingJid = group.jid
        defer { actingJid = nil }
        do {
            try await store.deleteImGroupRecord(imJid: group.jid)
        } catch {
            localError = error.localizedDescription
        }
    }
}

/// Target selector sheet (Agent -> Workspace -> Session / Workspace) for `ChannelBindingsSectionContent`.
private struct ChannelBindingTargetPickerSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    let group: AvailableImGroup

    @State private var selectedAgentFilter = "__all__"
    @State private var selectedWorkspaceJid = ""
    @State private var selectedSessionId = ""
    @State private var activationMode: ImActivationMode = .auto
    @State private var audienceMode: ImAudienceMode = .everyone
    @State private var isLoadingSessions = false
    @State private var isSaving = false
    @State private var errorMessage: String?
    @State private var confirmingForce = false

    private var availableAgentFilters: [(id: String, name: String)] {
        var seen: [String: String] = [:]
        for ws in store.workspaces where ws.readOnly != true {
            if let aid = ws.agentProfileId, !aid.isEmpty {
                let name = ws.agentProfileName ?? store.agentProfiles.first(where: { $0.id == aid })?.name ?? aid
                seen[aid] = name
            }
        }
        return seen.sorted { $0.value < $1.value }.map { ($0.key, $0.value) }
    }

    private var bindableWorkspaces: [WorkspaceGroup] {
        store.workspaces.filter { ws in
            guard ws.readOnly != true else { return false }
            if selectedAgentFilter != "__all__" {
                return ws.agentProfileId == selectedAgentFilter
            }
            return true
        }
    }

    private var bindableSessions: [SessionInfo] {
        (store.sessionsByWorkspace[selectedWorkspaceJid] ?? []).filter(\.isImBindable)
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

                Section("聊天信息") {
                    LabeledContent("聊天名称", value: group.name)
                    LabeledContent("渠道", value: ImBindingPolicy.channelDisplayName(group.channelType))
                    LabeledContent("类型", value: group.conversationKind.displayName)
                }

                Section(group.bindingScope == .workspace ? "绑定目标工作区" : "绑定目标会话") {
                    if availableAgentFilters.count > 1 {
                        Picker("按智能体筛选", selection: $selectedAgentFilter) {
                            Text("全部智能体").tag("__all__")
                            ForEach(availableAgentFilters, id: \.id) { agent in
                                Text(agent.name).tag(agent.id)
                            }
                        }
                        .onChange(of: selectedAgentFilter) { _, _ in
                            if !bindableWorkspaces.contains(where: { $0.jid == selectedWorkspaceJid }) {
                                selectedWorkspaceJid = bindableWorkspaces.first?.jid ?? ""
                                if group.bindingScope == .session {
                                    Task { await ensureSessionsLoaded(for: selectedWorkspaceJid) }
                                }
                            }
                        }
                    }

                    if bindableWorkspaces.isEmpty {
                        Text("暂无可绑定的工作区")
                            .foregroundStyle(.secondary)
                    } else {
                        Picker("工作区", selection: $selectedWorkspaceJid) {
                            ForEach(bindableWorkspaces) { ws in
                                Text(ws.name).tag(ws.jid)
                            }
                        }
                        .onChange(of: selectedWorkspaceJid) { _, newJid in
                            if group.bindingScope == .session {
                                Task { await ensureSessionsLoaded(for: newJid) }
                            }
                        }
                    }

                    if group.bindingScope == .session {
                        if isLoadingSessions {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("正在加载工作区会话…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } else if bindableSessions.isEmpty {
                            Text("该工作区暂无可绑定的普通会话，请先在该工作区新建会话。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            Picker("会话", selection: $selectedSessionId) {
                                ForEach(bindableSessions) { session in
                                    Text(session.name).tag(session.id)
                                }
                            }
                        }
                    }
                }

                Section("响应策略") {
                    Picker("触发方式", selection: $activationMode) {
                        ForEach(ImBindingPolicy.availableActivationModes(for: group)) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }

                    if group.channelType.lowercased() == "feishu" && (group.conversationKind == .group || group.conversationKind == .topic) {
                        Picker("响应范围", selection: $audienceMode) {
                            ForEach(ImAudienceMode.allCases) { mode in
                                Text(mode.label).tag(mode)
                            }
                        }
                    }
                }
            }
            .navigationTitle("设置绑定目标")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSaving ? "保存中…" : "保存") {
                        Task { await submit(force: false) }
                    }
                    .disabled(isSaving || !canSubmit)
                    .accessibilityIdentifier("im-target-picker-save")
                }
            }
            .confirmationDialog("该聊天已绑定其他目标，是否强制切换？", isPresented: $confirmingForce, titleVisibility: .visible) {
                Button("强制切换绑定", role: .destructive) {
                    Task { await submit(force: true) }
                }
                Button("取消", role: .cancel) {}
            }
            .task {
                activationMode = group.resolvedActivationMode
                audienceMode = group.resolvedAudienceMode
                let candidates = [group.effectiveBoundWorkspaceJid, store.selectedWorkspaceJid].compactMap { $0 }
                let initialWs = candidates.first(where: { jid in
                    bindableWorkspaces.contains(where: { $0.jid == jid })
                }) ?? bindableWorkspaces.first?.jid ?? ""
                selectedWorkspaceJid = initialWs
                if group.bindingScope == .session && !initialWs.isEmpty {
                    await ensureSessionsLoaded(for: initialWs)
                    if selectedWorkspaceJid == initialWs,
                       let existing = group.effectiveBoundSessionId,
                       bindableSessions.contains(where: { $0.id == existing }) {
                        selectedSessionId = existing
                    } else if selectedWorkspaceJid == initialWs {
                        selectedSessionId = bindableSessions.first?.id ?? ""
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 460)
        #endif
    }

    private var canSubmit: Bool {
        guard let scope = group.bindingScope else { return false }
        if selectedWorkspaceJid.isEmpty { return false }
        if scope == .session {
            return !selectedSessionId.isEmpty
        }
        return true
    }

    private func ensureSessionsLoaded(for workspaceJid: String) async {
        guard !workspaceJid.isEmpty else { return }
        if (store.sessionsByWorkspace[workspaceJid] ?? []).isEmpty {
            isLoadingSessions = true
            await store.refreshSessions(workspaceJid: workspaceJid)
            guard selectedWorkspaceJid == workspaceJid else { return }
            isLoadingSessions = false
        }
        guard selectedWorkspaceJid == workspaceJid else { return }
        if !bindableSessions.contains(where: { $0.id == selectedSessionId }) {
            selectedSessionId = bindableSessions.first?.id ?? ""
        }
    }

    private func submit(force: Bool) async {
        guard let scope = group.bindingScope else {
            errorMessage = ImBindingPolicy.unknownConversationKindHint
            return
        }
        errorMessage = nil
        isSaving = true
        defer { isSaving = false }
        let isFeishuGroupOrTopic = group.channelType.lowercased() == "feishu"
            && (group.conversationKind == .group || group.conversationKind == .topic)
        do {
            try await store.updateGlobalImBinding(
                imJid: group.jid,
                targetMainJid: scope == .workspace ? selectedWorkspaceJid : nil,
                targetSessionId: scope == .session ? selectedSessionId : nil,
                unbind: false,
                force: force,
                activationMode: activationMode,
                audienceMode: isFeishuGroupOrTopic ? audienceMode : nil
            )
            dismiss()
        } catch let apiError as HappyClawAPIError {
            if case let .serverError(status, _, code) = apiError {
                if status == 409 && !force {
                    confirmingForce = true
                    return
                }
                if code == "session_not_bindable" {
                    errorMessage = "所选会话不可绑定（自动化、团队工作项或话题子会话不支持绑定）。"
                    return
                }
            }
            errorMessage = apiError.localizedDescription
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
