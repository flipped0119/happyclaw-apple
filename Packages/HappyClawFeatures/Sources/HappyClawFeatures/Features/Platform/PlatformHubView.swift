import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens

/// 平台中心：紧凑宽度使用单列导航，常规宽度使用分栏导航。
struct PlatformHubView: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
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

    var body: some View {
        @Bindable var bindableScene = scene

        Group {
            if isCompact {
                NavigationStack(path: $bindableScene.platformPath) {
                    hubCompactList
                        .navigationDestination(for: PlatformDestination.self) { destination in
                            destinationView(for: destination)
                        }
                }
            } else {
                NavigationSplitView {
                    hubSplitList(selection: $bindableScene.selectedPlatformDestination)
                        .navigationSplitViewColumnWidth(min: 270, ideal: 310, max: 380)
                } detail: {
                    NavigationStack {
                        destinationView(for: scene.selectedPlatformDestination ?? .appearance)
                            .navigationDestination(for: PlatformDestination.self) { destination in
                                destinationView(for: destination)
                            }
                    }
                }
                .navigationSplitViewStyle(.balanced)
            }
        }
        .task(id: scene.selectedWorkspaceJid) {
            await store.loadPlatformOverviewIfNeeded()
            await store.refreshInbox()
        }
        #if os(iOS)
        .onChange(of: horizontalSizeClass) { _, newSizeClass in
            let next = HCAdaptiveNavigationPolicy.transitionPlatformState(
                toRegular: newSizeClass == .regular,
                compactPath: scene.platformPath,
                splitSelection: scene.selectedPlatformDestination
            )
            scene.platformPath = next.compactPath
            scene.selectedPlatformDestination = next.splitSelection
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

            ForEach(PlatformMenu.hubCategories, id: \.self) { category in
                let items = PlatformMenu.entries(in: category, matching: searchText)
                if !items.isEmpty {
                    Section(category.rawValue) {
                        ForEach(items) { entry in
                            NavigationLink(value: entry.destination) {
                                featureRow(entry: entry)
                            }
                            .listRowBackground(palette.surface)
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

            ForEach(PlatformMenu.hubCategories, id: \.self) { category in
                let items = PlatformMenu.entries(in: category, matching: searchText)
                if !items.isEmpty {
                    Section(category.rawValue) {
                        ForEach(items) { entry in
                            featureRow(entry: entry)
                                .tag(entry.destination)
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
                Text(store.serverURLString)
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

    private func featureRow(entry: PlatformMenu.Entry) -> some View {
        HStack(spacing: 12) {
            HCTelegramSettingsIcon(
                systemName: entry.systemImage,
                color: HCPlatformIconStyle.color(for: entry.destination),
                size: 28
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title)
                    .font(.subheadline.weight(.medium))
                Text(entry.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            if let badge = badgeCount(for: entry.destination) {
                Text(badge)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private func badgeCount(for destination: PlatformDestination) -> String? {
        switch destination {
        case .memory:
            guard let workspace = scene.selectedWorkspaceJid,
                  store.loadedMemoryWorkspaceJid == workspace else { return "—" }
        case .workItems, .skills, .mcpServers, .plugins, .channels:
            guard store.loadedPlatformCounts.contains(destination) else { return "—" }
        default: break
        }
        switch destination {
        case .memory: return "\(store.memoryItems.count)"
        case .workItems: return "\(store.workItems.count)"
        case .skills: return "\(store.skills.filter(\.enabled).count)/\(store.skills.count)"
        case .mcpServers: return "\(store.mcpServers.filter(\.enabled).count)"
        case .plugins: return "\(store.plugins.count)"
        case .channels: return "\(store.channelAccounts.filter(\.enabled).count)"
        case .appearance: return store.appearance.separateLightDarkThemes ? "日夜独立" : store.appearance.colorScheme.displayName
        case .voiceInput: return scene.environment.voicePreferences.engine.displayName.replacingOccurrences(of: "（推荐）", with: "")
        default: return nil
        }
    }

    private func destinationView(for destination: PlatformDestination) -> some View {
        PlatformDestinationRouterView(destination: destination)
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
