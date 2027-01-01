import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens

/// 「设置」标签页：紧凑宽度使用单列导航，常规宽度使用分栏导航（regular 窗口中以内嵌大尺寸 Sheet 呈现）。
struct PlatformHubView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    #if canImport(UIKit)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @State private var searchText = ""
    var isEmbeddedInSheet: Bool = false
    var onDismissSheet: (() -> Void)? = nil

    private var isRegularWidth: Bool {
        #if canImport(UIKit)
        horizontalSizeClass == .regular
        #else
        true
        #endif
    }

    var body: some View {
        @Bindable var bindableScene = scene

        Group {
            if !isRegularWidth {
                NavigationStack(path: $bindableScene.platformPath) {
                    hubCompactList
                        .toolbar {
                            if isEmbeddedInSheet, let onDismissSheet {
                                HCSheetClose(id: "settings-sheet-close", doneOnMac: true, action: onDismissSheet)
                            }
                        }
                        .navigationDestination(for: PlatformDestination.self) { destination in
                            destinationView(for: destination)
                                #if canImport(UIKit)
                                .toolbar(.hidden, for: .tabBar)
                                #endif
                        }
                }
            } else {
                let splitSelectionBinding = Binding<PlatformDestination?>(
                    get: { scene.selectedPlatformDestination },
                    set: { next in
                        let changed = scene.selectedPlatformDestination != next
                        scene.selectedPlatformDestination = next
                        if changed {
                            if !scene.platformDetailPath.isEmpty {
                                scene.platformDetailPath = []
                            }
                            if !scene.platformPath.isEmpty {
                                scene.platformPath = []
                            }
                        }
                    }
                )
                NavigationSplitView {
                    hubSplitList(selection: splitSelectionBinding)
                        .navigationSplitViewColumnWidth(min: 270, ideal: 310, max: 380)
                } detail: {
                    NavigationStack(path: $bindableScene.platformDetailPath) {
                        destinationView(for: scene.selectedPlatformDestination ?? .appearance)
                            .toolbar {
                                if isEmbeddedInSheet, let onDismissSheet {
                                    HCSheetClose(
                                        id: "settings-sheet-close",
                                        doneOnMac: true,
                                        placement: .confirmationAction,
                                        action: onDismissSheet
                                    )
                                }
                            }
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
        #if canImport(UIKit)
        .onChange(of: horizontalSizeClass) { _, newSizeClass in
            let next = HCAdaptiveNavigationPolicy.transitionPlatformState(
                toRegular: newSizeClass == .regular,
                compactPath: scene.platformPath,
                splitSelection: scene.selectedPlatformDestination,
                detailPath: scene.platformDetailPath
            )
            scene.platformPath = next.compactPath
            scene.selectedPlatformDestination = next.splitSelection
            scene.platformDetailPath = next.detailPath
        }
        #endif
    }

    @ViewBuilder
    private var hubCompactList: some View {
        List {
            Section {
                NavigationLink(value: PlatformDestination.inbox) { inboxRow }
                    .listRowBackground(palette.groupedCard)
            }
            overviewErrors
            if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Section {
                    NavigationLink(value: PlatformDestination.settings) {
                        accountHeaderRow
                    }
                    .listRowBackground(palette.groupedCard)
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
                            .listRowBackground(palette.groupedCard)
                        }
                    }
                }
            }
        }
        .hcGroupedListStyle()
        .searchable(text: $searchText, prompt: "搜索功能与设置")
        .navigationTitle(AppTab.platform.title)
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
        .searchable(text: $searchText, prompt: "搜索功能与设置")
        .navigationTitle(AppTab.platform.title)
        .refreshable {
            await store.refreshPlatformOverview()
        }
    }

    private var inboxRow: some View {
        HStack(spacing: 12) {
            HCTelegramSettingsIcon(
                systemName: "tray.fill",
                color: HCPlatformIconStyle.color(for: .inbox),
                size: 28
            )
            Text("待处理收件箱")
                .hcFont(.meta, weight: .medium)
            Spacer(minLength: 6)
            if let badge = PendingInbox.badgeText(for: store.pendingInboxBadgeCount) {
                Text(badge)
                    .hcFont(.caption, weight: .semibold)
                    .monospacedDigit()
                    .foregroundStyle(palette.accent)
            }
        }
        .padding(.vertical, 2)
        // 合成一个元素：否则标签会落到图标、文字和数字上各读一遍。
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("待处理收件箱，\(store.pendingInboxBadgeCount) 项")
    }

    @ViewBuilder private var overviewErrors: some View {
        let automationError = scene.accountSession?.automationsStore.overviewError
        // domainErrors 也装着文件预览、删除消息等页面自己的错误，这里只显示平台数据的。
        let keys = PlatformHubView.overviewErrorKeys(in: store.domainErrors)
        if automationError != nil || !keys.isEmpty {
            Section("加载失败 · 可下拉重试") {
                AutomationErrorRows(messages: [automationError].compactMap { $0 })
                DomainLoadErrorRow(keys: keys)
            }
        }
    }

    /// 平台中心自己加载的数据；接口缺失时这些键本就不会写入（见 AppStore+PlatformDomains）。
    nonisolated static func overviewErrorKeys(in domainErrors: [String: String]) -> [String] {
        PlatformDomainKey.overview.filter { domainErrors[$0] != nil }
    }

    /// At accessibility text sizes the name, server and status stack vertically instead of being
    /// squeezed into one row (they were clipped there).
    nonisolated static func stacksAccountHeader(_ size: DynamicTypeSize) -> Bool {
        size.isAccessibilitySize
    }

    private var accountHeaderRow: some View {
        let stacked = Self.stacksAccountHeader(dynamicTypeSize)
        let layout = stacked
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            HStack(spacing: 12) {
                HCBrandMark(size: 42)
                VStack(alignment: .leading, spacing: 2) {
                    Text(store.currentUser?.displayName ?? store.currentUser?.username ?? "HappyClaw")
                        .hcFont(.title, weight: .semibold)
                        .lineLimit(stacked ? 3 : 1)
                    Text(store.serverURLString)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(stacked ? 3 : 1)
                        .truncationMode(.middle)
                }
                .layoutPriority(1)
            }
            if !stacked { Spacer(minLength: 8) }
            HCStatusBadge(
                store.wsConnected ? "在线" : "离线",
                tone: store.wsConnected ? .success : .neutral,
                showDot: true
            )
            .fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(store.wsConnected ? "实时连接已建立" : "实时连接未建立")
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
                    .hcFont(.meta, weight: .medium)
                Text(entry.subtitle)
                    .hcFont(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 6)
            if let badge = badgeCount(for: entry.destination) {
                Text(badge)
                    .hcFont(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private func badgeCount(for destination: PlatformDestination) -> String? {
        switch destination {
        case .workItems:
            guard let account = scene.accountSession, !account.isClosed,
                  store.loadedPlatformCounts.contains(destination) else { return "—" }
            return "\(account.workItemsStore.needsMeItems.count)"
        case .appearance:
            let appearance = scene.environment.preferences.appearance
            return appearance.separateLightDarkThemes ? "日夜独立" : appearance.colorScheme.displayName
        case .voiceInput: return scene.environment.preferences.voicePreferences.engine.displayName.replacingOccurrences(of: "（推荐）", with: "")
        default: return nil
        }
    }

    private func destinationView(for destination: PlatformDestination) -> some View {
        PlatformDestinationRouterView(destination: destination)
            .hcReadableDetailMargins()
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
