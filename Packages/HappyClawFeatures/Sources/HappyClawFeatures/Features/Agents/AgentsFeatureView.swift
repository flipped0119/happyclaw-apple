import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

#if os(iOS)
import UIKit
#endif

/// Native `.insetGrouped` Agent Profiles manager with `.searchable` and native Form detail push.
struct AgentsFeatureView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @State private var searchText = ""

    private var filteredProfiles: [AgentProfile] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return store.agentProfiles }
        return store.agentProfiles.filter {
            $0.name.lowercased().contains(q)
                || ($0.identityPrompt?.lowercased().contains(q) ?? false)
                || ($0.modelSummary?.lowercased().contains(q) ?? false)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                DomainLoadErrorRow(keys: ["agents"])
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
                            Text("在对话中通过 Agent Builder 创建具备独立 IDENTITY / SOUL / AGENTS / TOOLS 的专属智能体。")
                        } actions: {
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
                            NavigationLink {
                                AgentProfileDetailView(profile: profile)
                            } label: {
                                agentRow(profile)
                            }
                        }
                    }
                }
            }
            #if os(iOS)
            .listStyle(.insetGrouped)
            #endif
            .searchable(text: $searchText, prompt: "搜索智能体名称或职责")
            .navigationTitle("智能体")
            .task {
                await store.loadAgentsIfNeeded()
            }
            .refreshable {
                await store.loadAgentsIfNeeded(force: true)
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

private struct AgentProfileDetailView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    let profile: AgentProfile

    var body: some View {
        Form {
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
                            #if os(iOS)
                            UIPasteboard.general.string = content
                            #endif
                            store.showToast("已复制 \(title)")
                        } label: {
                            Label("复制内容", systemImage: "doc.on.doc")
                        }
                    }
                }
        }
    }
}
