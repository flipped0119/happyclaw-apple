import SwiftUI
import HappyClawDesignSystem
import HappyClawKit

/// Compact badge rendered on session rows when a session is linked to one or more IM / Feishu chats.
struct HCLinkedImBadge: View {
    let groups: [LinkedImGroup]

    init(groups: [LinkedImGroup]?) {
        self.groups = groups ?? []
    }

    var body: some View {
        if !groups.isEmpty {
            HStack(spacing: 3) {
                Image(systemName: iconName)
                    .font(.system(size: 8.5, weight: .semibold))
                Text(labelText)
                    .font(.system(size: 9.5, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(tintColor)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(tintColor.opacity(0.14)))
            .accessibilityLabel("已绑定 \(groups.map(\.name).joined(separator: "、"))")
        }
    }

    private var isFeishuPrimary: Bool {
        groups.contains { $0.jid.lowercased().hasPrefix("feishu:") }
    }

    private var iconName: String {
        isFeishuPrimary ? "paperplane.fill" : "link"
    }

    private var tintColor: Color {
        isFeishuPrimary ? .blue : .teal
    }

    private var labelText: String {
        if groups.count == 1, let first = groups.first {
            let prefix = ImBindingPolicy.channelDisplayName(ImBindingPolicy.inferChannelType(fromJid: first.jid))
            return prefix
        }
        return isFeishuPrimary ? "飞书 ×\(groups.count)" : "IM ×\(groups.count)"
    }
}

/// Modal sheet for binding IM / Feishu chats to a specific Session (`direct` / `group`)
/// or to a specific Workspace (`topic` thread-map groups).
struct ImBindingSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    let target: HCImBindingTarget

    @State private var searchText = ""
    @State private var channelFilter = "all"
    @State private var actingJid: String?
    @State private var errorMessage: String?
    @State private var conflictPendingGroup: AvailableImGroup?
    @State private var teamModeGroup: AvailableImGroup?

    private var targetSession: SessionInfo? {
        guard case let .session(wsJid, sessionId, _) = target else { return nil }
        return store.sessionsByWorkspace[wsJid]?.first(where: { $0.id == sessionId })
    }

    private var sessionNotBindable: Bool {
        guard case .session = target else { return false }
        if let session = targetSession {
            return !session.isImBindable
        }
        return false
    }

    private var targetScope: ImBindingScope {
        switch target {
        case .session: return .session
        case .workspace: return .workspace
        }
    }

    private var channelFilters: [String] {
        let types = Set(store.imGroups.map { $0.channelType.lowercased() })
        return ["all"] + types.sorted()
    }

    private var scopedGroups: [AvailableImGroup] {
        store.imGroups.filter { group in
            guard group.bindingScope == targetScope else { return false }
            return matchesFilters(group)
        }
    }

    private var unknownKindGroups: [AvailableImGroup] {
        store.imGroups.filter { group in
            guard group.conversationKind == .unknown else { return false }
            return matchesFilters(group)
        }
    }

    private func matchesFilters(_ group: AvailableImGroup) -> Bool {
        if channelFilter != "all" && group.channelType.lowercased() != channelFilter {
            return false
        }
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !q.isEmpty {
            let hay = "\(group.name) \(group.jid) \(group.accountName ?? "") \(group.boundTargetName ?? "") \(group.boundWorkspaceName ?? "")"
            if !hay.localizedCaseInsensitiveContains(q) { return false }
        }
        return true
    }

    private var boundToTargetGroups: [AvailableImGroup] {
        scopedGroups.filter { isBoundToCurrentTarget($0) }
    }

    private var availableOtherGroups: [AvailableImGroup] {
        scopedGroups.filter { !isBoundToCurrentTarget($0) }
    }

    var body: some View {
        NavigationStack {
            List {
                if let errorMessage, !errorMessage.isEmpty {
                    Section {
                        Text(errorMessage)
                            .font(.callout)
                            .foregroundStyle(.red)
                    }
                }

                if sessionNotBindable {
                    Section {
                        Label(
                            "该会话属于自动化、团队路由/工作项或话题映射专用会话，不能直接绑定私聊或普通群。",
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .foregroundStyle(.orange)
                    }
                }

                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Image(systemName: targetScope == .session ? "bubble.left.and.bubble.right.fill" : "folder.fill")
                                .foregroundStyle(.blue)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(targetTitle)
                                    .font(.headline)
                                Text(targetSubtitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        TextField("搜索群名称、账号或 JID", text: $searchText)
                            .textFieldStyle(.roundedBorder)

                        if channelFilters.count > 2 {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(channelFilters, id: \.self) { ch in
                                        Button {
                                            channelFilter = ch
                                        } label: {
                                            Text(ch == "all" ? "全部渠道" : ImBindingPolicy.channelDisplayName(ch))
                                                .font(.caption.weight(.medium))
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 5)
                                                .background(
                                                    Capsule().fill(channelFilter == ch ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.12))
                                                )
                                                .foregroundStyle(channelFilter == ch ? Color.accentColor : .secondary)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }

                Section("已绑定到当前\(targetScope == .session ? "会话" : "工作区")（\(boundToTargetGroups.count)）") {
                    if boundToTargetGroups.isEmpty {
                        Text(targetScope == .session ? "尚未绑定任何私聊或普通群" : "尚未绑定任何话题群")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(boundToTargetGroups) { group in
                            boundGroupRow(group)
                        }
                    }
                }

                Section("可绑定的\(targetScope == .session ? "私聊与普通群" : "话题群")（\(availableOtherGroups.count)）") {
                    if store.isLoadingImGroups && store.imGroups.isEmpty {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("正在加载 IM 聊天列表…")
                                .foregroundStyle(.secondary)
                        }
                    } else if availableOtherGroups.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("没有找到更多可绑定的\(targetScope == .session ? "私聊或普通群" : "话题群")。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text("若刚把飞书机器人拉入群聊，请点击右上角「同步」刷新最新群列表。")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    } else {
                        ForEach(availableOtherGroups) { group in
                            availableGroupRow(group)
                        }
                    }
                }

                if !unknownKindGroups.isEmpty {
                    Section("类型未知，暂不可绑定（\(unknownKindGroups.count)）") {
                        Text(ImBindingPolicy.unknownConversationKindHint)
                            .font(.caption)
                            .foregroundStyle(.orange)
                        ForEach(unknownKindGroups) { group in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(group.name)
                                        .font(.subheadline.weight(.medium))
                                    channelChip(group)
                                    kindChip(group.conversationKind)
                                }
                                if let accountName = group.accountName, !accountName.isEmpty {
                                    Text("账号：\(accountName)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
            .navigationTitle(targetScope == .session ? "飞书 / IM 会话绑定" : "工作区话题群绑定")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                        .accessibilityIdentifier("im-sheet-close-button")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task { await syncGroups() }
                    } label: {
                        if store.isSyncingImGroups {
                            ProgressView()
                        } else {
                            Label("同步", systemImage: "arrow.triangle.2.circlepath")
                        }
                    }
                    .disabled(store.isSyncingImGroups)
                    .accessibilityIdentifier("im-sheet-sync-button")
                }
            }
            .confirmationDialog(
                "确认切换绑定？",
                isPresented: Binding(
                    get: { conflictPendingGroup != nil },
                    set: { if !$0 { conflictPendingGroup = nil } }
                ),
                titleVisibility: .visible,
                presenting: conflictPendingGroup
            ) { group in
                Button("强制切换到当前目标", role: .destructive) {
                    conflictPendingGroup = nil
                    Task { await bind(group: group, force: true) }
                }
                Button("取消", role: .cancel) { conflictPendingGroup = nil }
            } message: { group in
                let existing = group.boundTargetName ?? group.boundWorkspaceName ?? "其他会话/工作区"
                Text("「\(group.name)」当前已绑定到「\(existing)」。继续操作将把消息路由切换到当前目标。")
            }
            .sheet(item: $teamModeGroup) { group in
                TeamModeSheet(
                    workspaceJid: target.workspaceJid,
                    channelJid: group.jid,
                    channelName: group.name
                )
            }
            .task {
                await store.refreshImGroups(workspaceJid: target.workspaceJid)
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 540)
        #endif
    }

    // MARK: - Rows

    @ViewBuilder
    private func boundGroupRow(_ group: AvailableImGroup) -> some View {
        let isBusy = actingJid == group.jid
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(group.name)
                            .font(.subheadline.weight(.semibold))
                        channelChip(group)
                        kindChip(group.conversationKind)
                    }
                    if let accountName = group.accountName, !accountName.isEmpty {
                        Text("账号：\(accountName)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button(role: .destructive) {
                    Task { await unbind(group: group) }
                } label: {
                    if isBusy {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("解绑")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isBusy)
                .accessibilityIdentifier("im-sheet-unbind-\(group.jid)")
            }

            // Inline response policy pickers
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

            if group.senderAllowlistLocked {
                HStack(spacing: 8) {
                    Image(systemName: "lock.shield.fill")
                        .foregroundStyle(.orange)
                    Text("历史发送者限制生效中，新成员消息可能被忽略。")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("解除限制") {
                        Task { await unlockAllowlist(group: group) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(isBusy)
                    .accessibilityIdentifier("im-sheet-unlock-\(group.jid)")
                }
            }

            if ImBindingPolicy.canCarryTeamMode(group) {
                Button {
                    teamModeGroup = group
                } label: {
                    Label("配置飞书群团队模式（Team Mode）", systemImage: "person.3.sequence.fill")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityIdentifier("im-sheet-team-\(group.jid)")
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func availableGroupRow(_ group: AvailableImGroup) -> some View {
        let isBusy = actingJid == group.jid
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(group.name)
                        .font(.subheadline.weight(.medium))
                    channelChip(group)
                    kindChip(group.conversationKind)
                }
                if let accountName = group.accountName, !accountName.isEmpty {
                    Text("账号：\(accountName)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if group.isBound {
                    let targetDesc = [group.boundWorkspaceName, group.boundTargetName]
                        .compactMap { $0 }
                        .filter { !$0.isEmpty }
                        .joined(separator: " / ")
                    Text("已绑定至：\(targetDesc.isEmpty ? "其他目标" : targetDesc)")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            }
            Spacer()
            Button {
                Task { await bind(group: group, force: false) }
            } label: {
                if isBusy {
                    ProgressView().controlSize(.small)
                } else {
                    Text(group.isBound ? "切换绑定" : "绑定")
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(isBusy || sessionNotBindable)
            .accessibilityIdentifier("im-sheet-bind-\(group.jid)")
        }
        .padding(.vertical, 2)
    }

    private func channelChip(_ group: AvailableImGroup) -> some View {
        Text(ImBindingPolicy.channelDisplayName(group.channelType))
            .font(.caption2.weight(.semibold))
            .foregroundStyle(group.channelType.lowercased() == "feishu" ? .blue : .teal)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(Capsule().fill((group.channelType.lowercased() == "feishu" ? Color.blue : Color.teal).opacity(0.14)))
    }

    private func kindChip(_ kind: ImConversationKind) -> some View {
        Text(kind.displayName)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(Color.secondary.opacity(0.12)))
    }

    // MARK: - Helpers & Actions

    private var targetTitle: String {
        switch target {
        case let .session(_, _, sessionName): return sessionName
        case let .workspace(_, workspaceName): return workspaceName
        }
    }

    private var targetSubtitle: String {
        switch target {
        case .session:
            return "私聊和普通群绑定到此会话后，IM 消息会直接进入该会话上下文。"
        case .workspace:
            return "话题群绑定到此工作区后，每个群话题会自动映射为一个独立会话。"
        }
    }

    private func isBoundToCurrentTarget(_ group: AvailableImGroup) -> Bool {
        switch target {
        case let .session(_, sessionId, _):
            return group.effectiveBoundSessionId == sessionId
        case let .workspace(workspaceJid, _):
            return group.effectiveBoundSessionId == nil && group.effectiveBoundWorkspaceJid == workspaceJid
        }
    }

    private func syncGroups() async {
        errorMessage = nil
        do {
            _ = try await store.syncImGroups(workspaceJid: target.workspaceJid)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func bind(group: AvailableImGroup, force: Bool) async {
        errorMessage = nil
        actingJid = group.jid
        defer { actingJid = nil }
        do {
            switch target {
            case let .session(wsJid, sessionId, _):
                try await store.bindSessionImGroup(
                    workspaceJid: wsJid,
                    sessionId: sessionId,
                    imJid: group.jid,
                    force: force
                )
            case let .workspace(wsJid, _):
                try await store.bindWorkspaceImGroup(
                    workspaceJid: wsJid,
                    imJid: group.jid,
                    force: force
                )
            }
        } catch let apiError as HappyClawAPIError {
            if case let .serverError(status, _, code) = apiError {
                if status == 409 && !force {
                    conflictPendingGroup = group
                    return
                }
                if code == "session_not_bindable" {
                    errorMessage = "当前会话不可绑定（自动化、团队工作项或话题子会话不支持绑定）。"
                    return
                }
            }
            errorMessage = apiError.localizedDescription
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func unbind(group: AvailableImGroup) async {
        errorMessage = nil
        actingJid = group.jid
        defer { actingJid = nil }
        do {
            switch target {
            case let .session(wsJid, sessionId, _):
                try await store.unbindSessionImGroup(workspaceJid: wsJid, sessionId: sessionId, imJid: group.jid)
            case let .workspace(wsJid, _):
                try await store.unbindWorkspaceImGroup(workspaceJid: wsJid, imJid: group.jid)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func updatePolicy(
        group: AvailableImGroup,
        activationMode: ImActivationMode?,
        audienceMode: ImAudienceMode?
    ) async {
        errorMessage = nil
        actingJid = group.jid
        defer { actingJid = nil }
        do {
            try await store.updateGlobalImBinding(
                imJid: group.jid,
                activationMode: activationMode,
                audienceMode: audienceMode
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func unlockAllowlist(group: AvailableImGroup) async {
        errorMessage = nil
        actingJid = group.jid
        defer { actingJid = nil }
        do {
            try await store.resetImSenderAllowlist(imJid: group.jid)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
