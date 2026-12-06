import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit

struct WorkItemSummaryRow: View {
    let item: WorkItem
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack { Text(item.title).font(.headline); Spacer(); Text(item.stageLabel).font(.caption).foregroundStyle(.secondary) }
            if let summary = item.attention ?? item.summary { Text(summary).font(.caption).lineLimit(2).foregroundStyle(.secondary) }
            if let workspace = item.workspaceName { Text(workspace).font(.caption2).foregroundStyle(.secondary) }
        }.padding(.vertical, 4)
    }
}
struct WorkItemDetailView: View {
    @Environment(AppStore.self) private var store
    let original: WorkItem
    @State private var action: Bool?
    private var item: WorkItem { store.workItemDetailsById[original.id] ?? store.workItems.first { $0.id == original.id } ?? original }
    var body: some View {
        List {
            DomainLoadErrorRow(keys: ["workItem-" + item.id])
            LabeledContent("状态", value: item.stageLabel)
            if let workspace = item.workspaceName { LabeledContent("工作区", value: workspace) }
            if let question = item.attention { Section("等待你回答") { Text(question).textSelection(.enabled) } }
            Section("结果摘要") { Text(item.summary ?? "暂无摘要").textSelection(.enabled) }
            if let jid = item.workspaceJid, let sid = item.agentId {
                Button("打开会话并回答", systemImage: "bubble.left") { Task { await store.selectSession(workspaceJid: jid, sessionId: sid, switchToChat: true) } }.frame(minHeight: 44)
            }
            if !item.isEnded {
                Section("操作") {
                    if item.needsApproval { Button("批准", systemImage: "checkmark.circle") { action = true }.frame(minHeight: 44) }
                    Button("停止工作项", systemImage: "stop.circle", role: .destructive) { action = false }.frame(minHeight: 44)
                }.disabled(store.workflowBusyKeys.contains("workItem-" + item.id))
            }
        }
        .navigationTitle(item.title)
        .task(id: item.id) { await store.loadWorkItem(id: item.id) }
        .refreshable { await store.loadWorkItem(id: item.id) }
        .confirmationDialog(action == true ? "批准此工作项？" : "停止此工作项？", isPresented: Binding(get: { action != nil }, set: { if !$0 { action = nil } }), titleVisibility: .visible) {
            Button(action == true ? "批准并继续执行" : "确认停止", role: action == true ? nil : .destructive) {
                if let approve = action { action = nil; Task { await store.actOnWorkItem(item, approve: approve) } }
            }
        } message: { Text(action == true ? "批准后，智能体将获得此工作项的写入权限。" : "将停止该工作项的后续执行。") }
    }
}

struct MemoryDetailView: View {
    @Environment(AppStore.self) private var store
    let original: WorkspaceMemoryItem
    let workspaceJid: String
    @State private var current: WorkspaceMemoryItem
    @State private var title: String
    @State private var content: String
    @State private var editing = false
    @State private var ready = false
    @State private var saving = false
    @State private var versions: [WorkspaceMemoryItem] = []
    @State private var nextCursor: String?
    init(item: WorkspaceMemoryItem, workspaceJid: String) {
        original = item; self.workspaceJid = workspaceJid
        _current = State(initialValue: item); _title = State(initialValue: item.title); _content = State(initialValue: item.content)
    }
    var body: some View {
        Form {
            DomainLoadErrorRow(keys: ["memoryAction", "memoryVersions"])
            Section("记忆 · 版本 \(current.revision)") {
                if editing {
                    TextField("标题", text: $title)
                    TextEditor(text: $content).frame(minHeight: 240).accessibilityLabel("记忆完整内容")
                    Button(saving ? "保存中…" : "保存更改") {
                        saving = true
                        Task {
                            if let updated = await store.saveMemory(current, workspaceJid: workspaceJid, title: title, content: content) {
                                current = updated; editing = false
                                await loadVersions()
                            }
                            saving = false
                        }
                    }.disabled(saving || !AppStore.isValidMemory(title: title, content: content)).frame(minHeight: 44)
                    Button("取消编辑") { title = current.title; content = current.content; editing = false }.disabled(saving).frame(minHeight: 44)
                } else {
                    Text(current.title).font(.headline)
                    Text(current.content).textSelection(.enabled)
                    Button("编辑记忆", systemImage: "pencil") { editing = true }.disabled(!ready).frame(minHeight: 44)
                }
                Button("重新加载最新版本", systemImage: "arrow.clockwise") { Task { await reload() } }.disabled(saving).frame(minHeight: 44)
            }
            Section("历史版本") {
                ForEach(versions, id: \.revision) { version in
                    DisclosureGroup("版本 \(version.revision) · \(version.title)") {
                        Text(version.content).textSelection(.enabled)
                    }
                }
                if nextCursor != nil {
                    Button("加载更早版本") { Task { await loadVersions(cursor: nextCursor) } }.frame(minHeight: 44)
                }
                if versions.isEmpty { Text("暂无版本记录").foregroundStyle(.secondary) }
            }
        }
        .navigationTitle("记忆详情")
        .task(id: original.id) { await reload(); await loadVersions() }
    }
    private func reload() async {
        if let value = await store.loadMemoryItem(original, workspaceJid: workspaceJid) {
            current = value; title = value.title; content = value.content; editing = false; ready = true
        }
    }
    private func loadVersions(cursor: String? = nil) async {
        if let page = await store.loadMemoryVersions(current, workspaceJid: workspaceJid, cursor: cursor) {
            if cursor == nil { versions = page.versions } else { versions += page.versions }
            nextCursor = page.nextCursor
        }
    }
}

struct PendingInboxView: View {
    @Environment(AppStore.self) private var store
    var body: some View {
        List {
            DomainLoadErrorRow(keys: ["automations", "workItems", "inboxQuestions"] + store.domainErrors.keys.filter { $0.hasPrefix("inboxTrace-") } + store.automations.map { "runs-" + $0.id })
            if store.inboxItems.isEmpty { ContentUnavailableView("暂无待处理事项", systemImage: "tray") }
            ForEach(store.inboxItems) { item in
                switch item.target {
                case let .session(key):
                    let (wsJid, sid) = SessionAddress.split(key)
                    let stopping = sid.map { store.isSessionStopping(workspaceJid: wsJid, sessionId: $0) } ?? false
                    HStack(spacing: 8) {
                        Button { Task { await store.openInboxSession(key) } } label: { row(item) }
                            .buttonStyle(.plain)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        if item.kind == .running, let sid {
                            Button {
                                HCHaptics.medium()
                                Task { _ = await store.interruptSession(workspaceJid: wsJid, sessionId: sid) }
                            } label: {
                                Label(stopping ? "停止中" : "中断", systemImage: "stop.circle.fill")
                                    .font(.caption.weight(.semibold))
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
                    if let work = store.workItems.first(where: { $0.id == id }) {
                        NavigationLink { WorkItemDetailView(original: work) } label: { row(item) }
                    }
                case let .automation(id):
                    if let automation = store.automations.first(where: { $0.id == id }) {
                        NavigationLink { AutomationDetailView(original: automation) } label: { row(item) }
                    }
                }
            }
        }
        .navigationTitle("待处理收件箱（\(store.pendingInboxCount)）")
        .task { await store.refreshInbox() }
        .refreshable { await store.refreshInbox() }
    }
    private func row(_ item: PendingInboxItem) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon(item.kind)).frame(width: 28)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title).font(.subheadline.weight(.semibold))
                Text(item.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(2)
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
