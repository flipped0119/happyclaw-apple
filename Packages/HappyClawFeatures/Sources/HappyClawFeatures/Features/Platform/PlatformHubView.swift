import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens

/// Adaptive Platform Hub driven by `FeatureRegistry`:
/// - Compact width (iPhone / folded iPhone Duo 5.4"): single-column `NavigationStack`
/// - Regular width (iPad / unfolded iPhone Duo 7.6" / macOS): native two-column `NavigationSplitView`
struct PlatformHubView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @State private var searchText = ""

    private var isCompact: Bool {
        #if os(iOS)
        return horizontalSizeClass == .compact
        #else
        return false
        #endif
    }

    private let hubCategories: [FeatureCategory] = [
        .knowledgeAndTasks,
        .capabilities,
        .observability,
        .personalization,
    ]

    var body: some View {
        @Bindable var bindableStore = store

        Group {
            if isCompact {
                NavigationStack(path: $bindableStore.platformPath) {
                    hubCompactList
                        .navigationDestination(for: PlatformDestination.self) { destination in
                            destinationView(for: destination)
                        }
                }
            } else {
                NavigationSplitView {
                    hubSplitList(selection: $bindableStore.selectedPlatformDestination)
                        .navigationSplitViewColumnWidth(min: 270, ideal: 310, max: 380)
                } detail: {
                    NavigationStack {
                        destinationView(for: store.selectedPlatformDestination ?? .appearance)
                            .navigationDestination(for: PlatformDestination.self) { destination in
                                destinationView(for: destination)
                            }
                    }
                }
                .navigationSplitViewStyle(.balanced)
            }
        }
        .task(id: store.selectedWorkspaceJid) {
            await store.loadPlatformOverviewIfNeeded()
            await store.refreshInbox()
        }
        #if os(iOS)
        .onChange(of: horizontalSizeClass) { _, newSizeClass in
            let next = HCAdaptiveNavigationPolicy.transitionPlatformState(
                toRegular: newSizeClass == .regular,
                compactPath: store.platformPath,
                splitSelection: store.selectedPlatformDestination
            )
            store.platformPath = next.compactPath
            store.selectedPlatformDestination = next.splitSelection
        }
        #endif
    }

    @ViewBuilder
    private var hubCompactList: some View {
        List {
            Section {
                NavigationLink(value: PlatformDestination.inbox) { inboxRow }
                    .listRowBackground(palette.surface)
            }
            overviewErrors
            if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Section {
                    NavigationLink(value: PlatformDestination.settings) {
                        accountHeaderRow
                    }
                    .listRowBackground(palette.surface)
                }
            }

            ForEach(hubCategories, id: \.self) { category in
                let items = filteredFeatures(in: category)
                if !items.isEmpty {
                    Section(category.rawValue) {
                        ForEach(items) { descriptor in
                            if let dest = descriptor.platformDestination {
                                NavigationLink(value: dest) {
                                    featureRow(descriptor: descriptor, dest: dest)
                                }
                                .listRowBackground(palette.surface)
                            }
                        }
                    }
                }
            }
        }
        .hcGroupedListStyle()
        .searchable(text: $searchText, prompt: "搜索平台能力与设置")
        .navigationTitle("平台中心")
        .refreshable {
            await store.refreshPlatformOverview()
        }
    }

    @ViewBuilder
    private func hubSplitList(selection: Binding<PlatformDestination?>) -> some View {
        List(selection: selection) {
            Section { inboxRow.tag(PlatformDestination.inbox) }
            overviewErrors
            if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Section {
                    accountHeaderRow
                        .tag(PlatformDestination.settings)
                }
            }

            ForEach(hubCategories, id: \.self) { category in
                let items = filteredFeatures(in: category)
                if !items.isEmpty {
                    Section(category.rawValue) {
                        ForEach(items) { descriptor in
                            if let dest = descriptor.platformDestination {
                                featureRow(descriptor: descriptor, dest: dest)
                                    .tag(dest)
                            }
                        }
                    }
                }
            }
        }
        .hcSidebarListStyle()
        .searchable(text: $searchText, prompt: "搜索平台能力与设置")
        .navigationTitle("平台中心")
        .refreshable {
            await store.refreshPlatformOverview()
        }
    }

    private var inboxRow: some View {
        HStack {
            Label("待处理收件箱", systemImage: "tray")
            Spacer()
            Text("\(store.pendingInboxCount)").monospacedDigit()
        }
        // 合成一个元素：否则标签会落到图标、文字和数字上各读一遍。
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("待处理收件箱，\(store.pendingInboxCount) 项")
    }

    @ViewBuilder private var overviewErrors: some View {
        if !store.domainErrors.isEmpty {
            Section("加载失败 · 可下拉重试") {
                DomainLoadErrorRow(keys: store.domainErrors.keys.sorted())
            }
        }
    }

    private var accountHeaderRow: some View {
        HStack(spacing: 12) {
            HCBrandMark(size: 42)
            VStack(alignment: .leading, spacing: 2) {
                Text(store.currentUser?.displayName ?? store.currentUser?.username ?? "HappyClaw")
                    .font(.headline)
                Text(store.isDemoMode ? "交互式全功能 Demo 环境" : store.serverURLString)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            HCStatusBadge(
                store.monitorStatus.map { $0.healthy ? "健康" : "需关注" } ?? "未检查",
                tone: store.monitorStatus == nil ? .neutral : (store.monitorStatus?.healthy == false ? .warning : .success),
                showDot: true
            )
        }
        .padding(.vertical, 4)
    }

    private func featureRow(descriptor: WebFeatureDescriptor, dest: PlatformDestination) -> some View {
        HStack(spacing: 12) {
            HCTelegramSettingsIcon(
                systemName: descriptor.systemImage,
                color: HCPlatformIconStyle.color(for: dest),
                size: 28
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(descriptor.title)
                    .font(.subheadline.weight(.medium))
                Text(descriptor.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            if let badge = badgeCount(for: dest) {
                Text(badge)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private func filteredFeatures(in category: FeatureCategory) -> [WebFeatureDescriptor] {
        // Hide internal developer Web/API parity table from the end-user Platform Hub.
        let items = FeatureRegistry.features(in: category).filter { $0.platformDestination != .webParityRegistry }
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return items }
        return items.filter {
            $0.title.lowercased().contains(q)
                || $0.subtitle.lowercased().contains(q)
        }
    }

    private func badgeCount(for destination: PlatformDestination) -> String? {
        if !store.isDemoMode {
            switch destination {
            case .memory:
                guard let workspace = store.selectedWorkspaceJid,
                      store.loadedMemoryWorkspaceJid == workspace else { return "—" }
            case .workItems, .skills, .mcpServers, .plugins, .channels:
                guard store.loadedPlatformCounts.contains(destination) else { return "—" }
            default: break
            }
        }
        switch destination {
        case .memory: return "\(store.memoryItems.count)"
        case .workItems: return "\(store.workItems.count)"
        case .skills: return "\(store.skills.filter(\.enabled).count)/\(store.skills.count)"
        case .mcpServers: return "\(store.mcpServers.filter(\.enabled).count)"
        case .plugins: return "\(store.plugins.count)"
        case .channels: return "\(store.channelAccounts.filter(\.enabled).count)"
        case .appearance: return store.appearance.separateLightDarkThemes ? "日夜独立" : store.appearance.colorScheme.displayName
        case .voiceInput: return store.voicePreferences.engine.displayName.replacingOccurrences(of: "（推荐）", with: "")
        case .webParityRegistry: return "\(FeatureRegistry.allFeatures.count) 项"
        default: return nil
        }
    }

    @ViewBuilder
    private func destinationView(for destination: PlatformDestination) -> some View {
        switch destination {
        case .inbox:
            PendingInboxView()
        case .memory:
            MemoryFeatureView()
        case .workItems:
            WorkItemsStandaloneView()
        case .skills:
            SkillsFeatureView()
        case .mcpServers:
            McpServersFeatureView()
        case .plugins:
            PluginsFeatureView()
        case .channels:
            ChannelsFeatureView()
        case .usage:
            UsageBillingFeatureView()
        case .monitor:
            MonitorFeatureView()
        case .appearance:
            AppearanceSettingsView()
        case .voiceInput:
            VoiceInputSettingsView()
        case .settings:
            AccountSettingsView()
        case .webParityRegistry:
            WebParityRegistryView()
        }
    }
}

/// Keep endpoint failures visible alongside cached content and empty states.
struct DomainLoadErrorRow: View {
    @Environment(AppStore.self) private var store
    let keys: [String]

    var body: some View {
        ForEach(keys, id: \.self) { key in
            if let message = store.domainErrors[key] {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
