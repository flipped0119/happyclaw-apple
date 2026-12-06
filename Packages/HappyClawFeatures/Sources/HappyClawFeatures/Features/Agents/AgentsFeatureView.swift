import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

#if os(iOS)
import UIKit
#endif

/// Adaptive Agent Profiles manager:
/// - Compact width (iPhone / folded iPhone Duo 5.4"): single-column `NavigationStack`
/// - Regular width (iPad / unfolded iPhone Duo 7.6" / macOS): native two-column `NavigationSplitView`
struct AgentsFeatureView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @State private var searchText = ""
    @State private var creating = false
    @State private var selectedProfileId: String?

    private var isCompact: Bool {
        #if os(iOS)
        return horizontalSizeClass == .compact
        #else
        return false
        #endif
    }

    private var filteredProfiles: [AgentProfile] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return store.agentProfiles }
        return store.agentProfiles.filter {
            $0.name.lowercased().contains(q)
                || ($0.identityPrompt?.lowercased().contains(q) ?? false)
                || ($0.modelSummary?.lowercased().contains(q) ?? false)
        }
    }

    private var selectedProfile: AgentProfile? {
        if let id = selectedProfileId, let match = filteredProfiles.first(where: { $0.id == id }) {
            return match
        }
        return filteredProfiles.first
    }

    var body: some View {
        Group {
            if isCompact {
                NavigationStack {
                    agentListContent(isSplitView: false)
                }
            } else {
                NavigationSplitView {
                    agentListContent(isSplitView: true)
                        .navigationSplitViewColumnWidth(min: 260, ideal: 310, max: 380)
                } detail: {
                    NavigationStack {
                        if let profile = selectedProfile {
                            AgentProfileDetailView(profile: profile)
                        } else {
                            ContentUnavailableView(
                                "选择一个智能体",
                                systemImage: "sparkles",
                                description: Text("在左侧列表中选择智能体查看身份设定、默认模型与能力边界。")
                            )
                        }
                    }
                }
                .navigationSplitViewStyle(.balanced)
            }
        }
        .sheet(isPresented: $creating) { AgentEditor().id(store.systemIdentityGeneration) }
        .task {
            await store.loadAgentsIfNeeded()
            if selectedProfileId == nil {
                selectedProfileId = store.agentProfiles.first?.id
            }
        }
    }

    @ToolbarContentBuilder
    private var creationToolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            if store.canManageCapabilities {
                Button("新建智能体", systemImage: "plus") { creating = true }.frame(minHeight: 44)
            }
        }
    }

    @ViewBuilder
    private func agentListContent(isSplitView: Bool) -> some View {
        if isSplitView {
            List(selection: $selectedProfileId) {
                agentListSections(isSplitView: true)
            }
            .hcSidebarListStyle()
            .searchable(text: $searchText, prompt: "搜索智能体名称或职责")
            .navigationTitle("智能体")
            .toolbar { creationToolbar }
            .refreshable {
                await store.loadAgentsIfNeeded(force: true)
            }
        } else {
            List {
                agentListSections(isSplitView: false)
            }
            .hcGroupedListStyle()
            .searchable(text: $searchText, prompt: "搜索智能体名称或职责")
            .navigationTitle("智能体")
            .toolbar { creationToolbar }
            .refreshable {
                await store.loadAgentsIfNeeded(force: true)
            }
        }
    }

    @ViewBuilder
    private func agentListSections(isSplitView: Bool) -> some View {
        DomainLoadErrorRow(keys: ["agents"])
        ManagementError(key: "agentEdit")
        if !store.canManageCapabilities { PermissionNotice() }
        if store.isLoadingAgents && filteredProfiles.isEmpty {
            Section {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("正在加载智能体列表…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 8)
            }
        } else if filteredProfiles.isEmpty {
            if !searchText.isEmpty {
                ContentUnavailableView.search(text: searchText)
                    .listRowBackground(Color.clear)
            } else {
                ContentUnavailableView {
                    Label("暂无自定义智能体", systemImage: "sparkles")
                } description: {
                    Text("新建具备独立提示词、默认模型与能力边界的专属智能体。")
                } actions: {
                    Button("新建智能体") { creating = true }
                        .disabled(!store.canManageCapabilities)
                        .buttonStyle(.borderedProminent)
                        .frame(minHeight: 44)
                    Button("重新加载") {
                        Task { await store.loadAgentsIfNeeded(force: true) }
                    }
                    .buttonStyle(.bordered)
                }
                .listRowBackground(Color.clear)
            }
        } else {
            Section("智能体列表（\(filteredProfiles.count)）") {
                ForEach(filteredProfiles) { profile in
                    if isSplitView {
                        agentRow(profile)
                            .padding(.vertical, 2)
                            .tag(profile.id)
                    } else {
                        NavigationLink {
                            AgentProfileDetailView(profile: profile)
                        } label: {
                            agentRow(profile)
                        }
                    }
                }
            }
        }
    }

    private func agentRow(_ profile: AgentProfile) -> some View {
        HStack(spacing: 12) {
            if profile.isBuiltIn || (profile.avatarEmoji?.isEmpty ?? true) {
                HCBrandMark(size: 40)
            } else {
                Text(profile.avatarEmoji!)
                    .font(.title2)
                    .frame(width: 40, height: 40)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(palette.accentSoft))
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(profile.name)
                        .font(.subheadline.weight(.semibold))
                    if profile.isBuiltIn {
                        HCStatusBadge("内置主控", tone: .accent)
                    }
                }
                if let identity = profile.identityPrompt, !identity.isEmpty {
                    Text(identity)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                HStack(spacing: 8) {
                    Text(profile.modelSummary ?? "默认模型")
                    Text("·")
                    Text("\(profile.workspaceCount) 个工作区")
                }
                .font(.caption2)
                .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 2)
    }
}

struct AgentProfileDetailView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    let original: AgentProfile
    init(profile: AgentProfile) { self.original = profile }
    private var profile: AgentProfile { store.agentProfiles.first { $0.id == original.id } ?? original }
    @Environment(\.dismiss) private var dismiss
    @State private var editing = false
    @State private var deleting = false

    var body: some View {
        Form {
            ManagementError(key: "agentEdit")
            if store.canManageCapabilities {
                Section("管理") {
                    Button("编辑智能体") { editing = true }.frame(minHeight: 44)
                    if !profile.isBuiltIn {
                        Button("复制智能体") { Task { await store.duplicateAgent(profile) } }.frame(minHeight: 44)
                        Button("删除智能体", role: .destructive) { deleting = true }.frame(minHeight: 44)
                    } else { Text("内置智能体支持编辑，不能复制或删除").font(.caption) }
                }
            } else { PermissionNotice() }
            Section {
                HStack(spacing: 14) {
                    if profile.isBuiltIn || (profile.avatarEmoji?.isEmpty ?? true) {
                        HCBrandMark(size: 52)
                    } else {
                        Text(profile.avatarEmoji!)
                            .font(.largeTitle)
                            .frame(width: 52, height: 52)
                            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(palette.accentSoft))
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(profile.name)
                            .font(.headline)
                        Text(profile.modelSummary ?? "继承工作区模型策略")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
                LabeledContent("关联工作区", value: "\(profile.workspaceCount)")
                if !profile.tags.isEmpty {
                    LabeledContent("标签", value: profile.tags.joined(separator: " · "))
                }
            }

            promptSection("IDENTITY · 身份与职责", content: profile.identityPrompt)
            promptSection("SOUL · 原则与沟通风格", content: profile.soulPrompt)
            promptSection("AGENTS · 执行工作流", content: profile.agentsPrompt)
            promptSection("TOOLS · 能力与工具策略", content: profile.toolsPrompt)
        }
        .sheet(isPresented: $editing) { AgentEditor(profile: store.agentProfiles.first { $0.id == profile.id } ?? profile).id(store.systemIdentityGeneration) }
        .confirmationDialog("删除智能体？关联工作区时服务端会拒绝删除。", isPresented: $deleting, titleVisibility: .visible) {
            Button("删除智能体", role: .destructive) { Task { if await store.deleteAgent(profile) { dismiss() } } }
        }
        .navigationTitle(profile.name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    @ViewBuilder
    private func promptSection(_ title: String, content: String?) -> some View {
        let text = (content?.isEmpty == false) ? content! : "（未单独配置，继承默认规则）"
        Section(title) {
            Text(text)
                .font(.subheadline)
                .foregroundStyle((content?.isEmpty == false) ? .primary : .secondary)
                .textSelection(.enabled)
                .contextMenu {
                    if let content, !content.isEmpty {
                        Button {
                            HCClipboard.copy(content)
                            store.showToast("已复制 \(title)")
                        } label: {
                            Label("复制内容", systemImage: "doc.on.doc")
                        }
                    }
                }
        }
    }
}
