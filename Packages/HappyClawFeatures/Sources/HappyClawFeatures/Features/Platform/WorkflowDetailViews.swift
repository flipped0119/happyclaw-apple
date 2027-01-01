import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit

struct WorkItemDetailView: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    let original: WorkItem
    var onSelectSession: (() -> Void)? = nil
    @State private var action: Bool?

    var body: some View {
        let account = scene.accountSession
        let item = account?.workItemsStore.detailsByID[original.id] ?? original
        let recentMessages = account?.workItemsStore.recentMessagesByID[item.id] ?? []
        let presentation = account?.workItemsStore.presentation(for: item) ?? WorkItemPolicy.presentation(for: item)
        let missingEvidence = WorkItemPolicy.isMissingEvidence(item)
        let workspaceJid = item.workspaceJid?.trimmingCharacters(in: .whitespacesAndNewlines)
        let validWorkspaceJid = workspaceJid?.isEmpty == false ? workspaceJid : nil
        let rawWorkspaceName = item.workspaceName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let workspaceName = (rawWorkspaceName?.isEmpty == false ? rawWorkspaceName : nil)
            ?? validWorkspaceJid.flatMap { jid in store.workspaces.first(where: { $0.jid == jid })?.name }
        let executionSessionId = item.agentId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let originSessionId = item.originAgentId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasExecutionSession = validWorkspaceJid != nil && executionSessionId?.isEmpty == false
        let hasOriginSession = validWorkspaceJid != nil
            && originSessionId?.isEmpty == false
            && originSessionId != executionSessionId

        List {
            if let error = account?.workItemsStore.detailErrors[item.id] {
                Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.secondary)
            }
            if missingEvidence {
                Section {
                    WorkItemMissingEvidenceCallout()
                }
            }
            if let question = item.attention?.trimmingCharacters(in: .whitespacesAndNewlines), !question.isEmpty {
                Section("等待你回答") { Text(question).textSelection(.enabled) }
            }
            Section("状态与归属") {
                LabeledContent("状态") {
                    HStack(spacing: 6) {
                        if missingEvidence {
                            HCStatusBadge("缺验证", tone: .warning)
                        }
                        HCStatusBadge(
                            presentation.stageLabel,
                            tone: WorkflowTaskCard.badgeTone(for: presentation.tone),
                            showDot: presentation.showsActivityDot
                        )
                    }
                }
                if let workspaceName, !workspaceName.isEmpty {
                    LabeledContent("工作区", value: workspaceName)
                }
                if let origin = item.origin, !origin.isEmpty {
                    LabeledContent("来源", value: origin == "delegated" ? "委派后台任务" : (origin == "team" ? "团队协作任务" : origin))
                }
                if item.seq > 0 {
                    LabeledContent("编号", value: "#\(item.seq)")
                }
                if let updatedAt = item.updatedAt, !updatedAt.isEmpty {
                    LabeledContent("更新时间", value: LocalDateTimeFormatter.string(from: updatedAt))
                }
                if let endedAt = item.endedAt, !endedAt.isEmpty {
                    LabeledContent("结束时间", value: LocalDateTimeFormatter.string(from: endedAt))
                }
            }
            Section("结果摘要") { Text(item.summary ?? "暂无摘要").textSelection(.enabled) }
            WorkItemDetailSectionsView(item: item, recentMessages: recentMessages)
                .id(item.id)
            if let jid = validWorkspaceJid, hasExecutionSession || hasOriginSession {
                Section("关联会话") {
                    if let sid = executionSessionId, !sid.isEmpty {
                        Button(
                            item.stage == "answer" && !WorkItemPolicy.isEnded(item) ? "查看执行会话并回答" : "查看执行会话",
                            systemImage: "bubble.left"
                        ) {
                            HCHaptics.light()
                            onSelectSession?()
                            Task { await scene.selectSession(workspaceJid: jid, sessionId: sid, switchToChat: true) }
                        }
                        .frame(minHeight: 44)
                    }
                    if let originSid = originSessionId, !originSid.isEmpty, originSid != executionSessionId {
                        Button("回到发起会话", systemImage: "arrow.uturn.backward.circle") {
                            HCHaptics.light()
                            onSelectSession?()
                            Task { await scene.selectSession(workspaceJid: jid, sessionId: originSid, switchToChat: true) }
                        }
                        .frame(minHeight: 44)
                    }
                }
            }
            if !WorkItemPolicy.isEnded(item) {
                Section("操作") {
                    if item.needsApproval { Button("批准", systemImage: "checkmark.circle") { action = true }.frame(minHeight: 44) }
                    Button("停止工作项", systemImage: "stop.circle", role: .destructive) { action = false }.frame(minHeight: 44)
                }.disabled(account?.workItemsStore.busyItemIDs.contains(item.id) ?? true)
            }
        }
        .hcGroupedListStyle()
        .hcReadableDetailMargins()
        .navigationTitle(item.title)
        .task(id: item.id) { await account?.loadWorkItem(id: item.id) }
        .refreshable { await account?.loadWorkItem(id: item.id) }
        .confirmationDialog(action == true ? "批准此工作项？" : "停止此工作项？", isPresented: Binding(get: { action != nil }, set: { if !$0 { action = nil } }), titleVisibility: .visible) {
            Button(action == true ? "批准并继续执行" : "确认停止", role: action == true ? nil : .destructive) {
                if let approve = action { action = nil; Task { await account?.actOnWorkItem(item, approve: approve) } }
            }
        } message: { Text(action == true ? "批准后，智能体将获得此工作项的写入权限。" : "将停止该工作项的后续执行。") }
    }
}

struct MemoryDetailView: View {
    let account: AccountSession
    @State private var model: WorkspaceMemoryDetailScreenModel

    init(item: WorkspaceMemoryItem, workspaceJid: String, account: AccountSession) {
        self.account = account
        _model = State(initialValue: WorkspaceMemoryDetailScreenModel(item: item, workspaceJid: workspaceJid, accountID: account.id))
    }

    var body: some View {
        if account.isClosed {
            ContentUnavailableView("当前账号已退出", systemImage: "brain.head.profile")
        } else {
            Form {
                if let error = model.itemError {
                    Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.secondary)
                }
                Section("记忆 · 版本 \(model.item.revision)") {
                    Text(model.item.title).font(.headline)
                    Text(model.item.content).textSelection(.enabled)
                    Button("重新加载最新版本", systemImage: "arrow.clockwise") {
                        model.triggerReload(for: account)
                    }.frame(minHeight: 44).disabled(model.isLoadingItem)
                }
                Section {
                    OpenInWebButton(title: "在 Web 中编辑", route: .memory(workspaceJid: model.workspaceJid, itemId: model.itemId), systemImage: "square.and.pencil")
                } footer: {
                    Text("记忆的编辑和遗忘在 HappyClaw Web 中完成。")
                }
                Section("历史版本") {
                    if let error = model.versionsError {
                        Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(model.versions, id: \.revision) { version in
                        DisclosureGroup("版本 \(version.revision) · \(version.title)") {
                            Text(version.content).textSelection(.enabled)
                        }
                    }
                    if let cursor = model.nextCursor {
                        Button("加载更早版本") { model.triggerLoadMoreVersions(for: account, cursor: cursor) }
                            .frame(minHeight: 44).disabled(model.isLoadingVersions)
                    }
                    if model.versions.isEmpty { Text("暂无版本记录").foregroundStyle(.secondary) }
                }
            }
            .hcGroupedFormStyle()
            .navigationTitle("记忆详情")
            .task(id: model.itemId) {
                await model.reload(for: account)
                await model.loadVersions(for: account)
            }
            .onDisappear {
                model.cancelPending()
            }
        }
    }
}

struct PendingInboxView: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    var body: some View {
        let account = scene.accountSession
        let ledger = account?.automationsStore
        List {
            let errors = (ledger?.runErrors ?? [:]).sorted { $0.key < $1.key }.map { $0.value }
            AutomationErrorRows(messages: [ledger?.overviewError, ledger?.actionError].compactMap { $0 } + errors)
            DomainLoadErrorRow(keys: ["workItems", "inboxQuestions"] + store.domainErrors.keys.filter { $0.hasPrefix("inboxTrace-") })
            let items = store.inboxItems
            let actions = items.filter { $0.kind != .running }
            let running = items.filter { $0.kind == .running }
            if items.isEmpty {
                ContentUnavailableView("暂无待处理事项", systemImage: "tray")
                    .listRowBackground(Color.clear)
            }
            if !actions.isEmpty {
                Section("待你处理") { ForEach(actions) { inboxRow($0) } }
            }
            if !running.isEmpty {
                Section("运行中") { ForEach(running) { inboxRow($0) } }
            }
        }
        .hcGroupedListStyle()
        .navigationTitle("待处理收件箱（\(PendingInbox.badgeText(for: store.pendingInboxBadgeCount) ?? "0")）")
        .task { await store.refreshInbox() }
        .refreshable { await store.refreshInbox() }
    }

    @ViewBuilder
    private func inboxRow(_ item: PendingInboxItem) -> some View {
        let account = scene.accountSession
        switch item.target {
        case let .session(key):
            let (wsJid, sid) = SessionAddress.split(key)
            let stopping = sid.map { store.isSessionStopping(workspaceJid: wsJid, sessionId: $0) } ?? false
            HStack(spacing: 8) {
                Button { Task { await scene.openInboxSession(key) } } label: { row(item) }
                    .buttonStyle(.plain)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                if item.kind == .running, let sid {
                    Button {
                        HCHaptics.medium()
                        Task { _ = await store.interruptSession(workspaceJid: wsJid, sessionId: sid) }
                    } label: {
                        Label(stopping ? "停止中" : "中断", systemImage: "stop.circle.fill")
                            .hcFont(.caption, weight: .semibold)
                    }
                    .buttonStyle(.bordered)
                    .tint(.red)
                    .controlSize(.small)
                    .disabled(stopping)
                    .accessibilityLabel(stopping ? "正在停止 \(item.subtitle)" : "中断 \(item.subtitle)")
                }
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if item.kind == .running, let sid {
                    Button {
                        HCHaptics.medium()
                        Task { _ = await store.interruptSession(workspaceJid: wsJid, sessionId: sid) }
                    } label: {
                        Label(stopping ? "停止中" : "中断", systemImage: "stop.circle.fill")
                    }
                    .tint(.red)
                    .disabled(stopping)
                }
            }
        case let .workItem(id):
            if let work = scene.accountSession?.workItemsStore.item(id: id) {
                NavigationLink { WorkItemDetailView(original: work) } label: { row(item) }
            }
        case let .automation(id):
            if let account, let automation = account.automationsStore.items.first(where: { $0.id == id }) {
                HStack {
                    NavigationLink { AutomationDetailView(original: automation, account: account) } label: { row(item) }
                        .buttonStyle(.plain)
                    Spacer(minLength: 4)
                    markRead(id, runIDs: item.unreadFailureRunIDs, account: account).buttonStyle(.bordered).controlSize(.small)
                }
                .swipeActions { markRead(id, runIDs: item.unreadFailureRunIDs, account: account) }
            }
        }
    }

    private func markRead(_ id: String, runIDs: [String], account: AccountSession) -> some View {
        Button("标记已读") {
            HCHaptics.light()
            Task { await account.markAutomationFailuresRead(id: id, runIDs: runIDs) }
        }
        .disabled(account.automationsStore.isActing)
    }

    private func row(_ item: PendingInboxItem) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon(item.kind)).frame(width: 28)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title).hcFont(.meta, weight: .semibold)
                if item.occurrenceCount > 1 {
                    HCStatusBadge("\(item.occurrenceCount) 次失败", tone: .danger)
                }
                Text(item.subtitle).hcFont(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }.padding(.vertical, 4)
    }
    private func icon(_ kind: PendingInboxItem.Kind) -> String {
        switch kind {
        case .question: return "questionmark.bubble"
        case .approval: return "checkmark.seal"
        case .failure: return "exclamationmark.triangle"
        case .running: return "play.circle"
        }
    }
}
