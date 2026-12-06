import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Native `.insetGrouped` Workspace Memory v2 browser with `.searchable`, Toolbar kind filter `Menu`,
/// swipe-to-forget with `.confirmationDialog`, and Persona-style `HCSheetClose`/`HCSheetConfirm`.
struct MemoryFeatureView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @State private var selectedKind: MemoryKind? = nil
    @State private var searchQuery = ""
    @State private var showAddSheet = false
    @State private var memoryPendingForget: WorkspaceMemoryItem?
    @State private var newKind: MemoryKind = .fact
    @State private var newTitle = ""
    @State private var newContent = ""
    @State private var isSaving = false

    private var filtered: [WorkspaceMemoryItem] {
        store.memoryItems.filter { item in
            let kindMatch = selectedKind == nil || item.kind == selectedKind
            let queryMatch = searchQuery.isEmpty
                || item.title.localizedCaseInsensitiveContains(searchQuery)
                || item.content.localizedCaseInsensitiveContains(searchQuery)
            return kindMatch && queryMatch
        }
    }

    var body: some View {
        List {
            DomainLoadErrorRow(keys: ["memory", "memoryAction"])
            if filtered.isEmpty {
                if !searchQuery.isEmpty {
                    ContentUnavailableView.search(text: searchQuery)
                        .listRowBackground(Color.clear)
                } else {
                    ContentUnavailableView {
                        Label("暂无工作区记忆", systemImage: "brain.head.profile")
                    } description: {
                        Text("工作区记忆会在同一工作区的多个会话之间共享，沉淀事实、决策、经验与待办。")
                    } actions: {
                        Button("新增一条记忆") { showAddSheet = true }
                            .buttonStyle(.borderedProminent)
                    }
                    .listRowBackground(Color.clear)
                }
            } else {
                Section(selectedKind?.displayName ?? "全部记忆（\(filtered.count)）") {
                    ForEach(filtered) { item in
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
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                memoryPendingForget = item
                            } label: {
                                Label("遗忘", systemImage: "trash")
                            }
                        }
                        .contextMenu {
                            Button(role: .destructive) {
                                memoryPendingForget = item
                            } label: {
                                Label("遗忘此记忆", systemImage: "trash")
                            }
                        }
                    }
                }
            }
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        #endif
        .navigationTitle("工作区记忆")
        .searchable(text: $searchQuery, prompt: "搜索事实、决策或经验")
        .refreshable {
            if let wsJid = store.selectedWorkspaceJid {
                await store.refreshMemory(workspaceJid: wsJid, query: searchQuery.isEmpty ? nil : searchQuery)
            }
        }
        .task(id: store.selectedWorkspaceJid) {
            if let wsJid = store.selectedWorkspaceJid {
                await store.refreshMemory(workspaceJid: wsJid)
            }
        }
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

                Button {
                    showAddSheet = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("新增记忆")
            }
        }
        .confirmationDialog(
            "遗忘记忆「\(memoryPendingForget?.title ?? "")」？",
            isPresented: Binding(
                get: { memoryPendingForget != nil },
                set: { if !$0 { memoryPendingForget = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("确认遗忘", role: .destructive) {
                if let target = memoryPendingForget {
                    memoryPendingForget = nil
                    Task { await store.forgetMemory(target) }
                }
            }
            Button("取消", role: .cancel) { memoryPendingForget = nil }
        } message: {
            Text("该条目将被标记归档，不再参与后续对话的记忆召回。")
        }
        .sheet(isPresented: $showAddSheet) {
            NavigationStack {
                Form {
                    DomainLoadErrorRow(keys: ["memoryAction"])
                    Picker("分类", selection: $newKind) {
                        ForEach(MemoryKind.allCases) { kind in
                            Text(kind.displayName).tag(kind)
                        }
                    }
                    TextField("一句话标题", text: $newTitle)
                    TextField("详细说明", text: $newContent, axis: .vertical)
                        .lineLimit(3 ... 6)
                }
                .disabled(isSaving)
                .navigationTitle("新增记忆")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    HCSheetClose { showAddSheet = false }
                    HCSheetConfirm(isSaving ? "保存中…" : "保存", disabled: isSaving || !AppStore.isValidMemory(title: newTitle, content: newContent)) {
                        let kind = newKind
                        let title = newTitle
                        let content = newContent
                        isSaving = true
                        Task {
                            let saved = await store.addMemory(kind: kind, title: title, content: content)
                            isSaving = false
                            if saved {
                                showAddSheet = false
                                newTitle = ""
                                newContent = ""
                            }
                        }
                    }
                }
            }
            .presentationDetents([.medium])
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
    @State private var searchText = ""

    private var filtered: [WorkItem] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return store.workItems }
        return store.workItems.filter {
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
                    HCTaskRows(
                        filtered.enumerated().map { idx, item in
                            let status: HCTaskItem.Status = {
                                switch item.status {
                                case "running": return .running(step: idx + 1)
                                case "completed": return .completed
                                case "failed": return .failed
                                default: return .pending(step: idx + 1)
                                }
                            }()
                            var details: [HCTaskItem.Detail] = []
                            if let ws = item.workspaceName, !ws.isEmpty {
                                details.append(.init("所属工作区", meta: ws))
                            }
                            if let updated = item.updatedAt, !updated.isEmpty {
                                details.append(.init("更新时间", meta: LocalDateTimeFormatter.string(from: updated)))
                            }
                            return HCTaskItem(
                                id: item.id,
                                title: item.title,
                                subtitle: item.summary,
                                badge: item.status == "waiting_human" ? "等待确认" : nil,
                                status: status,
                                details: details
                            )
                        }
                    )
                    .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                    .listRowBackground(Color.clear)
                }
            }
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        #endif
        .searchable(text: $searchText, prompt: "搜索工作项")
        .navigationTitle("工作项队列")
        .task { await store.loadAutomationsAndWorkItemsIfNeeded() }
        .refreshable { await store.refreshPlatformOverview() }
    }
}
