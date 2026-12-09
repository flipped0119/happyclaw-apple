import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Native `.insetGrouped` Workspace Memory v2 browser with `.searchable`, Toolbar kind filter `Menu`,
/// read-only; adding, editing and forgetting memories happen in HappyClaw Web.
struct MemoryFeatureView: View {
    @Environment(SceneSession.self) private var scene
    @State private var model = WorkspaceMemoryScreenModel()
    @State private var selectedKind: MemoryKind? = nil
    @State private var searchQuery = ""

    private func filtered(_ items: [WorkspaceMemoryItem]) -> [WorkspaceMemoryItem] {
        items.filter { item in
            let kindMatch = selectedKind == nil || item.kind == selectedKind
            let queryMatch = searchQuery.isEmpty
                || item.title.localizedCaseInsensitiveContains(searchQuery)
                || item.content.localizedCaseInsensitiveContains(searchQuery)
            return kindMatch && queryMatch
        }
    }

    var body: some View {
        let account = scene.accountSession
        let workspaceJid = scene.selectedWorkspaceJid
        let target = WorkspaceMemoryScreenModel.Target(account: account, workspaceJid: workspaceJid)
        let displaysTarget = target != nil && model.target == target
        let visibleItems = displaysTarget ? filtered(model.items) : []
        List {
            if displaysTarget, let error = model.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if displaysTarget && model.isLoading && visibleItems.isEmpty {
                ProgressView("正在加载记忆…")
            } else if visibleItems.isEmpty {
                if !searchQuery.isEmpty {
                    ContentUnavailableView.search(text: searchQuery)
                        .listRowBackground(Color.clear)
                } else {
                    ContentUnavailableView {
                        Label("暂无工作区记忆", systemImage: "brain.head.profile")
                    } description: {
                        Text("工作区记忆会在同一工作区的多个会话之间共享，沉淀事实、决策、经验与待办。")
                    } actions: {
                        if let jid = scene.selectedWorkspaceJid {
                            OpenInWebButton(title: "在 Web 中新增记忆", route: .memory(workspaceJid: jid), systemImage: "plus")
                                .buttonStyle(.borderedProminent)
                        }
                    }
                    .listRowBackground(Color.clear)
                }
            } else {
                Section(selectedKind?.displayName ?? "全部记忆（\(visibleItems.count)）") {
                    ForEach(visibleItems) { item in
                        NavigationLink {
                            if let jid = workspaceJid, let account { MemoryDetailView(item: item, workspaceJid: jid, account: account) }
                        } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                HCStatusBadge(item.kind.displayName, tone: tone(for: item.kind))
                                Spacer()
                                Text("rev \(item.revision) · \(item.updatedAt?.prefix(10) ?? "")")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Text(item.title)
                                .font(.subheadline.weight(.semibold))
                            Text(item.content)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(4)
                        }
                        .padding(.vertical, 3)
                        }
                    }
                }
            }
        }
        .hcGroupedListStyle()
        .navigationTitle("工作区记忆")
        .searchable(text: $searchQuery, prompt: "搜索事实、决策或经验")
        .refreshable { await model.load(for: account, workspaceJid: workspaceJid, query: searchQuery, force: true) }
        .task(id: target) { await model.load(for: account, workspaceJid: workspaceJid) }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Menu {
                    Button {
                        selectedKind = nil
                    } label: {
                        Label("全部分类", systemImage: selectedKind == nil ? "checkmark" : "line.3.horizontal.decrease")
                    }
                    Divider()
                    ForEach(MemoryKind.allCases) { kind in
                        Button {
                            selectedKind = kind
                        } label: {
                            Label(kind.displayName, systemImage: selectedKind == kind ? "checkmark" : "tag")
                        }
                    }
                } label: {
                    Image(systemName: selectedKind == nil ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                }
                .accessibilityLabel("按记忆类型筛选")

                if let jid = scene.selectedWorkspaceJid {
                    OpenInWebButton(title: "在 Web 中管理记忆", route: .memory(workspaceJid: jid), systemImage: "square.and.pencil")
                }
            }
        }
    }

    private func tone(for kind: MemoryKind) -> HCStatusTone {
        switch kind {
        case .fact: return .neutral
        case .decision: return .accent
        case .lesson: return .success
        case .openLoop: return .warning
        }
    }
}

struct WorkItemsStandaloneView: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @State private var searchText = ""

    private var filtered: [WorkItem] {
        let items = scene.accountSession?.workItemsStore.items ?? []
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return items }
        return items.filter {
            $0.title.lowercased().contains(q)
                || ($0.summary?.lowercased().contains(q) ?? false)
                || ($0.workspaceName?.lowercased().contains(q) ?? false)
        }
    }

    var body: some View {
        List {
            DomainLoadErrorRow(keys: ["workItems"])
            if filtered.isEmpty {
                if !searchText.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                        .listRowBackground(Color.clear)
                } else {
                    ContentUnavailableView(
                        "暂无工作项",
                        systemImage: "checklist",
                        description: Text("所有等待审批或后台执行中的工作项会在这里统一呈现。")
                    )
                    .listRowBackground(Color.clear)
                }
            } else {
                Section("工作项队列（\(filtered.count)）") {
                    ForEach(Array(filtered.enumerated()), id: \.element.id) { index, item in
                        NavigationLink { WorkItemDetailView(original: item) } label: { WorkflowTaskCard(item: item, step: index + 1) }
                            .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                            .listRowBackground(Color.clear)
                    }

                }
            }
        }
        .hcGroupedListStyle()
        .searchable(text: $searchText, prompt: "搜索工作项")
        .navigationTitle("工作项队列")
        .task { await store.loadAutomationsAndWorkItemsIfNeeded() }
        .refreshable { await store.refreshPlatformOverview() }
    }
}

/// Native task cards shared by the automation queue and standalone work-item list.
struct WorkflowTaskCard: View {
    let item: WorkItem
    var step: Int = 1
    var body: some View {
        let status: HCTaskItem.Status = switch item.status {
        case "running": .running(step: step)
        case "completed": .completed
        case "failed": .failed
        default: .pending(step: step)
        }
        let details: [HCTaskItem.Detail] = [
            item.workspaceName.map { .init("所属工作区", meta: $0) },
            item.updatedAt.map { .init("更新时间", meta: LocalDateTimeFormatter.string(from: $0)) }
        ].compactMap { $0 }
        HCTaskRows([HCTaskItem(id: item.id, title: item.title, subtitle: item.summary,
            badge: item.status == "waiting_human" ? "等待确认" : nil, status: status, details: details)])
    }
}
