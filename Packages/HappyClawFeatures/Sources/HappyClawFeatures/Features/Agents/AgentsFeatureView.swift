import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit
import HappyClawFeatureSupport

#if canImport(UIKit)
import UIKit
#endif

/// Adaptive Agent Profiles manager:
/// - Compact width or embedded inside the unified regular split shell: single-column `NavigationStack`
///   bound to `scene.agentsCompactPath` (synced with `scene.agentsSelectedProfileId`) with `720 pt`
///   centered readable margins so there is never a nested `NavigationSplitView` and resizing preserves
///   the active profile detail.
/// - Standalone regular width: two-column `NavigationSplitView`.
struct AgentsFeatureView: View {
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    #if canImport(UIKit)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.hcSidebarTransientState) private var shellTransientState
    @State private var fallbackSearchText = ""
    @State private var measuredWidth: CGFloat = 0
    var embeddedInUnifiedSplit: Bool = false

    private var searchText: String {
        get { shellTransientState?.agentsSearchText ?? fallbackSearchText }
        nonmutating set {
            if let shellTransientState {
                shellTransientState.agentsSearchText = newValue
            } else {
                fallbackSearchText = newValue
            }
        }
    }

    private var searchTextBinding: Binding<String> {
        Binding(
            get: { searchText },
            set: { searchText = $0 }
        )
    }

    /// Kept in `SceneSession` so switching sections or resizing keeps the selection.
    private var selectedProfileId: String? {
        get { scene.agentsSelectedProfileId }
        nonmutating set { scene.agentsSelectedProfileId = newValue }
    }

    private var isRegularWidth: Bool {
        #if canImport(UIKit)
        horizontalSizeClass == .regular
        #else
        true
        #endif
    }

    private var usesSingleStack: Bool {
        #if canImport(UIKit)
        HCShellChromePolicy.agentsUsesSingleStack(
            isRegularWidth: isRegularWidth,
            embeddedInUnifiedSplit: embeddedInUnifiedSplit,
            containerWidth: measuredWidth,
            forbidsSplitView: true
        )
        #else
        HCShellChromePolicy.agentsUsesSingleStack(
            isRegularWidth: isRegularWidth,
            embeddedInUnifiedSplit: embeddedInUnifiedSplit,
            containerWidth: measuredWidth
        )
        #endif
    }

    private var account: AccountSession? {
        guard let account = scene.accountSession, !account.isClosed else { return nil }
        return account
    }

    private var canManageAgentProfiles: Bool { account?.canManageAgentProfiles == true }

    private var filteredProfiles: [AgentProfile] {
        account?.agentDirectory.filteredProfiles(matching: searchText) ?? []
    }

    private var selectedProfile: AgentProfile? {
        if let id = selectedProfileId, let match = filteredProfiles.first(where: { $0.id == id }) {
            return match
        }
        return filteredProfiles.first
    }

    var body: some View {
        @Bindable var bindableScene = scene

        Group {
            #if canImport(UIKit)
            NavigationStack(path: $bindableScene.agentsCompactPath) {
                agentListContent(isSplitView: false, selection: $bindableScene.agentsSelectedProfileId)
                    .hcReadableDetailMargins()
                    .navigationDestination(for: String.self) { profileId in
                        if let profile = account?.agentProfiles.first(where: { $0.id == profileId })
                            ?? filteredProfiles.first(where: { $0.id == profileId }) {
                            AgentProfileDetailView(profile: profile)
                        } else {
                            ContentUnavailableView(
                                "未找到该智能体",
                                systemImage: "sparkles",
                                description: Text("该智能体可能已被删除或尚未加载完成。")
                            )
                        }
                    }
            }
            .onChange(of: scene.agentsCompactPath) { _, path in
                if let last = path.last, scene.agentsSelectedProfileId != last {
                    scene.agentsSelectedProfileId = last
                }
            }
            #else
            if usesSingleStack {
                NavigationStack(path: $bindableScene.agentsCompactPath) {
                    agentListContent(isSplitView: false, selection: $bindableScene.agentsSelectedProfileId)
                        .hcReadableDetailMargins()
                        .navigationDestination(for: String.self) { profileId in
                            if let profile = account?.agentProfiles.first(where: { $0.id == profileId })
                                ?? filteredProfiles.first(where: { $0.id == profileId }) {
                                AgentProfileDetailView(profile: profile)
                            } else {
                                ContentUnavailableView(
                                    "未找到该智能体",
                                    systemImage: "sparkles",
                                    description: Text("该智能体可能已被删除或尚未加载完成。")
                                )
                            }
                        }
                }
                .onChange(of: scene.agentsCompactPath) { _, path in
                    if let last = path.last, scene.agentsSelectedProfileId != last {
                        scene.agentsSelectedProfileId = last
                    }
                }
            } else {
                NavigationSplitView {
                    agentListContent(isSplitView: true, selection: $bindableScene.agentsSelectedProfileId)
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
            #endif
        }
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { nextWidth in
            let sanitized = nextWidth.isFinite ? nextWidth : 0
            if abs(sanitized - measuredWidth) >= 1 {
                measuredWidth = sanitized
            }
        }
        .onChange(of: usesSingleStack) { _, nowSingleStack in
            let next = HCAdaptiveNavigationPolicy.transitionAgentSelection(
                toRegular: !nowSingleStack,
                compactPath: scene.agentsCompactPath,
                selectedProfileId: scene.agentsSelectedProfileId
            )
            scene.agentsCompactPath = next.compactPath
            scene.agentsSelectedProfileId = next.selectedProfileId
        }
        .task(id: account?.id) {
            let requestedAccount = account
            await requestedAccount?.loadAgentProfiles()
            guard !Task.isCancelled, account === requestedAccount else { return }
            let availableIds = (requestedAccount?.agentProfiles ?? []).map(\.id)
            let resolved = HCShellChromePolicy.resolvedAgentSelection(
                remembered: selectedProfileId,
                available: availableIds
            )
            if resolved != selectedProfileId { selectedProfileId = resolved }
            if !scene.agentsCompactPath.isEmpty {
                let valid = scene.agentsCompactPath.filter { availableIds.contains($0) }
                if valid != scene.agentsCompactPath { scene.agentsCompactPath = valid }
            }
        }
    }

    @ToolbarContentBuilder
    private var creationToolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            if canManageAgentProfiles {
                OpenInWebButton(title: "新建智能体", route: .newAgent, systemImage: "plus")
            }
        }
    }

    @ViewBuilder
    private func agentListContent(isSplitView: Bool, selection: Binding<String?>) -> some View {
        if isSplitView {
            List(selection: selection) {
                agentListSections(isSplitView: true)
            }
            .hcSidebarListStyle()
            .searchable(text: searchTextBinding, prompt: "搜索智能体名称或职责")
            .navigationTitle("智能体")
            .toolbar { creationToolbar }
            .refreshable {
                await account?.loadAgentProfiles(force: true)
            }
        } else {
            List {
                agentListSections(isSplitView: false)
            }
            .hcGroupedListStyle()
            .searchable(text: searchTextBinding, prompt: "搜索智能体名称或职责")
            .navigationTitle("智能体")
            .toolbar { creationToolbar }
            .refreshable {
                await account?.loadAgentProfiles(force: true)
            }
        }
    }

    @ViewBuilder
    private func agentListSections(isSplitView: Bool) -> some View {
        AgentDirectoryErrorRow(directory: account?.agentDirectory)
        if !canManageAgentProfiles { PermissionNotice() }
        if account?.agentDirectory.isLoading == true && filteredProfiles.isEmpty {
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
                    OpenInWebButton(title: "在 Web 中新建智能体", route: .newAgent, systemImage: "plus")
                        .disabled(!canManageAgentProfiles)
                        .buttonStyle(.borderedProminent)
                    Button("重新加载") {
                        Task { await account?.loadAgentProfiles(force: true) }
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
                        NavigationLink(value: profile.id) {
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
                Text(profile.avatarEmoji ?? "")
                    .font(.title2)
                    .frame(width: 40, height: 40)
                    .background(HappyClawRadius.lg.shape.fill(palette.accentSoft))
                    .accessibilityHidden(true)
            }

            VStack(alignment: .leading, spacing: 3) {
                // At accessibility sizes the badge moves under the name; beside it the name broke
                // mid-word ("HappyCl / aw").
                let nameLayout = dynamicTypeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                    : AnyLayout(HStackLayout(spacing: 6))
                nameLayout {
                    Text(profile.name)
                        .hcFont(.meta, weight: .semibold)
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                    if profile.isBuiltIn {
                        HCStatusBadge("内置主控", tone: .accent)
                    }
                }
                if let identity = profile.identityPrompt, !identity.isEmpty {
                    Text(identity)
                        .hcFont(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                // One Text so the line wraps as prose; separate views split into ragged columns.
                Text(Self.metaLine(model: profile.modelSummary, workspaceCount: profile.workspaceCount))
                    .hcFont(.micro, weight: .regular)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            // Separators start at the text, not at the emoji avatar (an emoji is a Text too).
            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    nonisolated static func metaLine(model: String?, workspaceCount: Int) -> String {
        let trimmed = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return "\(trimmed.isEmpty ? "默认模型" : trimmed) · \(workspaceCount) 个工作区"
    }
}

struct AgentDirectoryErrorRow: View {
    let directory: AgentDirectory?

    var body: some View {
        if let error = directory?.errorMessage {
            Label(error, systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

struct AgentProfileDetailView: View {
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    let original: AgentProfile
    init(profile: AgentProfile) { self.original = profile }
    private var profile: AgentProfile { scene.accountSession?.agentProfiles.first { $0.id == original.id } ?? original }
    private var canManageAgentProfiles: Bool { scene.accountSession?.canManageAgentProfiles == true }

    var body: some View {
        Form {
            if canManageAgentProfiles {
                Section {
                    OpenInWebButton(title: "在 Web 中编辑", route: .agent(id: profile.id), systemImage: "square.and.pencil")
                } footer: {
                    Text("智能体的编辑、复制和删除在 HappyClaw Web 中完成。")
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

            if let mcpPolicy = profile.mcpPolicy {
                mcpPolicySection(mcpPolicy)
            }

            promptSection("IDENTITY · 身份与职责", content: profile.identityPrompt)
            promptSection("SOUL · 原则与沟通风格", content: profile.soulPrompt)
            promptSection("AGENTS · 执行工作流", content: profile.agentsPrompt)
            promptSection("TOOLS · 能力与工具策略", content: profile.toolsPrompt)
        }
        .hcGroupedFormStyle()
        .hcReadableDetailMargins()
        .navigationTitle(profile.name)
        #if canImport(UIKit)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    @ViewBuilder
    private func mcpPolicySection(_ policy: AgentProfileMCPPolicy) -> some View {
        Section {
            LabeledContent("策略", value: policy.mode.displayLabel)
            if policy.showsServerList {
                if policy.servers.isEmpty {
                    Text("未指定 MCP 服务器")
                        .hcFont(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(policy.servers) { server in
                        HStack(spacing: 8) {
                            Text(server.id)
                                .hcFont(.meta)
                                .foregroundStyle(palette.textPrimary)
                                .textSelection(.enabled)
                            Spacer(minLength: 8)
                            if server.isOptional {
                                HCStatusBadge("可选", tone: .neutral)
                            }
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel(server.isOptional ? "\(server.id)，可选" : server.id)
                    }
                }
            }
        } header: {
            Text("MCP 服务器")
        } footer: {
            if policy.showsServerList && policy.hasOptionalServers {
                Text("标为可选的 MCP 被停用或删除时，运行会跳过它；其余所选 MCP 不可用时，智能体不会启动。")
            }
        }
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
                            scene.store.showToast("已复制 \(title)")
                        } label: {
                            Label("复制内容", systemImage: "doc.on.doc")
                        }
                    }
                }
        }
    }
}
