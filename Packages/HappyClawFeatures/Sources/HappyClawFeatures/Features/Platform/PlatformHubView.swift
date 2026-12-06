import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens

/// Native `.insetGrouped` Platform Hub driven by `FeatureRegistry` with native `NavigationLink`s and `.searchable`.
struct PlatformHubView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @State private var searchText = ""

    private let hubCategories: [FeatureCategory] = [
        .knowledgeAndTasks,
        .capabilities,
        .observability,
        .personalization,
    ]

    var body: some View {
        @Bindable var bindableStore = store

        NavigationStack(path: $bindableStore.platformPath) {
            List {
                Section {
                    NavigationLink(value: PlatformDestination.inbox) {
                        HStack { Label("待处理收件箱", systemImage: "tray"); Spacer(); Text("\(store.pendingInboxCount)").monospacedDigit() }
                    }.accessibilityLabel("待处理收件箱，\(store.pendingInboxCount) 项")
                }
                if !store.domainErrors.isEmpty {
                    Section("加载失败 · 可下拉重试") {
                        ForEach(store.domainErrors.keys.sorted(), id: \.self) { key in
                            Text(store.domainErrors[key] ?? "")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Section {
                        NavigationLink(value: PlatformDestination.settings) {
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
                    }
                }

                ForEach(hubCategories, id: \.self) { category in
                    let items = filteredFeatures(in: category)
                    if !items.isEmpty {
                        Section(category.rawValue) {
                            ForEach(items) { descriptor in
                                if let dest = descriptor.platformDestination {
                                    NavigationLink(value: dest) {
                                        HStack(spacing: 12) {
                                            Image(systemName: descriptor.systemImage)
                                                .hcScaledFont(size: 15, weight: .semibold)
                                                .foregroundStyle(palette.accent)
                                                .frame(width: 30, height: 30)
                                                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(palette.accentSoft))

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
                                }
                            }
                        }
                    }
                }
            }
            #if os(iOS)
            .listStyle(.insetGrouped)
            #endif
            .searchable(text: $searchText, prompt: "搜索平台能力与设置")
            .navigationTitle("平台中心")
            .navigationDestination(for: PlatformDestination.self) { destination in
                destinationView(for: destination)
            }
            .task(id: store.selectedWorkspaceJid) {
                await store.loadPlatformOverviewIfNeeded()
                await store.refreshInbox()
            }
            .refreshable {
                await store.refreshPlatformOverview()
            }
        }
    }

    private func filteredFeatures(in category: FeatureCategory) -> [WebFeatureDescriptor] {
        let items = FeatureRegistry.features(in: category)
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return items }
        return items.filter {
            $0.title.lowercased().contains(q)
                || $0.subtitle.lowercased().contains(q)
                || $0.webRoute.lowercased().contains(q)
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
