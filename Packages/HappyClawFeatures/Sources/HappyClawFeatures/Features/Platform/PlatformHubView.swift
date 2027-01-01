import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens

/// 「设置」标签页：
/// - Sheet 嵌入态（`isEmbeddedInSheet == true`）严禁挂载 `NavigationSplitView`（防 iOS 27 `UISplitViewController._solveLayout`
///   在 Sheet / 窄宽测量中死循环 OOM 崩溃，FLP-499）：实测宽 >= 640pt 用轻量自定义两列 `HStack`（270pt 列表 + Divider + 右侧 `NavigationStack`），
///   窄宽 < 640pt 用单列 `NavigationStack`。
/// - 独立展示态仅在常规宽且实测容器宽 >= 640pt 时使用 `NavigationSplitView`，其余强制单列 `NavigationStack`。
struct PlatformHubView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    #if canImport(UIKit)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @State private var searchText = ""
    @State private var measuredWidth: CGFloat = 0
    var isEmbeddedInSheet: Bool = false
    var onDismissSheet: (() -> Void)? = nil

    private var isRegularWidth: Bool {
        #if canImport(UIKit)
        horizontalSizeClass == .regular
        #else
        true
        #endif
    }

    private var layoutMode: HCShellChromePolicy.PlatformHubLayoutMode {
        HCShellChromePolicy.platformHubLayoutMode(
            isEmbeddedInSheet: isEmbeddedInSheet,
            isRegularWidth: isRegularWidth,
            containerWidth: measuredWidth
        )
    }

    private var resolvedTwoColumnLayout: Bool? {
        HCShellChromePolicy.resolvedPlatformTwoColumnState(
            isEmbeddedInSheet: isEmbeddedInSheet,
            isRegularWidth: isRegularWidth,
            measuredWidth: measuredWidth
        )
    }

    var body: some View {
        @Bindable var bindableScene = scene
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

        Group {
            switch layoutMode {
            case .singleStack:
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
            case .sheetCustomTwoColumn:
                HStack(spacing: 0) {
                    NavigationStack {
                        hubSheetSidebarList(selection: splitSelectionBinding)
                    }
                    .frame(width: HCShellChromePolicy.sheetTwoColumnSidebarWidth)
                    Divider()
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
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            case .splitView:
                NavigationSplitView {
                    hubSplitList(selection: splitSelectionBinding)
                        #if canImport(UIKit)
                        .navigationSplitViewColumnWidth(HCShellChromePolicy.fixedUIKitSecondarySplitColumnWidth)
                        #else
                        .navigationSplitViewColumnWidth(min: 270, ideal: 310, max: 380)
                        #endif
                } detail: {
                    NavigationStack(path: $bindableScene.platformDetailPath) {
                        destinationView(for: scene.selectedPlatformDestination ?? .appearance)
                            .navigationDestination(for: PlatformDestination.self) { destination in
                                destinationView(for: destination)
                            }
                    }
                }
                .navigationSplitViewStyle(.balanced)
            }
        }
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { nextWidth in
            let sanitized = nextWidth.isFinite ? nextWidth : 0
            if abs(sanitized - measuredWidth) >= 1 {
                measuredWidth = sanitized
            }
        }
        .task(id: scene.selectedWorkspaceJid) {
            await store.loadPlatformOverviewIfNeeded()
            await store.refreshInbox()
        }
        .onChange(of: resolvedTwoColumnLayout, initial: true) { _, nowTwoColumn in
            guard let nowTwoColumn else { return }
            let next = HCAdaptiveNavigationPolicy.transitionPlatformState(
                toRegular: nowTwoColumn,
                compactPath: scene.platformPath,
                splitSelection: scene.selectedPlatformDestination,
                detailPath: scene.platformDetailPath
            )
            if scene.platformPath != next.compactPath {
                scene.platformPath = next.compactPath
            }
            if scene.selectedPlatformDestination != next.splitSelection {
                scene.selectedPlatformDestination = next.splitSelection
            }
            if scene.platformDetailPath != next.detailPath {
                scene.platformDetailPath = next.detailPath
            }
        }
        .onChange(of: scene.platformPath) { _, newPath in
            guard resolvedTwoColumnLayout == false else { return }
            let synced = HCShellChromePolicy.syncedPlatformSelectionForSingleStackPath(newPath)
            if scene.selectedPlatformDestination != synced {
                scene.selectedPlatformDestination = synced
            }
        }
    }

    @ViewBuilder
    private func hubSheetSidebarList(selection: Binding<PlatformDestination?>) -> some View {
        let activeDestination = selection.wrappedValue ?? .appearance
        List {
            Section {
                sheetSidebarRow(destination: .inbox, isSelected: activeDestination == .inbox, selection: selection) {
                    inboxRow
                }
            }
            overviewErrors
            if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Section {
                    sheetSidebarRow(destination: .settings, isSelected: activeDestination == .settings, selection: selection) {
                        accountHeaderRow(compactColumn: true)
                    }
                }
            }

            ForEach(PlatformMenu.hubCategories, id: \.self) { category in
                let items = PlatformMenu.entries(in: category, matching: searchText)
                if !items.isEmpty {
                    Section(category.rawValue) {
                        ForEach(items) { entry in
                            sheetSidebarRow(
                                destination: entry.destination,
                                isSelected: activeDestination == entry.destination,
                                selection: selection
                            ) {
                                featureRow(entry: entry)
                            }
                        }
                    }
                }
            }
        }
        .hcGroupedListStyle()
        .contentMargins(.bottom, 24, for: .scrollContent)
        #if canImport(UIKit)
        .searchable(
            text: $searchText,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: "搜索功能与设置"
        )
        #else
        .searchable(text: $searchText, prompt: "搜索功能与设置")
        #endif
        .navigationTitle(AppTab.platform.title)
        .refreshable {
            await store.refreshPlatformOverview()
        }
    }

    private func sheetSidebarRow<Content: View>(
        destination: PlatformDestination,
        isSelected: Bool,
        selection: Binding<PlatformDestination?>,
        @ViewBuilder content: () -> Content
    ) -> some View {
        Button {
            HCHaptics.selection()
            selection.wrappedValue = destination
        } label: {
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(isSelected ? palette.accentSoft : palette.groupedCard)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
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
        accountHeaderRow(compactColumn: false)
    }

    @ViewBuilder
    private func accountHeaderRow(compactColumn: Bool) -> some View {
        let stacked = Self.stacksAccountHeader(dynamicTypeSize)
        if compactColumn && !stacked {
            HStack(spacing: 10) {
                HCBrandMark(size: 36)
                VStack(alignment: .leading, spacing: 3) {
                    Text(store.currentUser?.displayName ?? store.currentUser?.username ?? "HappyClaw")
                        .hcFont(.meta, weight: .semibold)
                        .lineLimit(1)
                    HStack(spacing: 5) {
                        Circle()
                            .fill(store.wsConnected ? palette.success : palette.textMuted)
                            .frame(width: 6, height: 6)
                            .accessibilityHidden(true)
                        Text(store.wsConnected ? "在线" : "离线")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(store.wsConnected ? palette.success : palette.textSecondary)
                            .fixedSize()
                            .accessibilityLabel(store.wsConnected ? "实时连接已建立" : "实时连接未建立")
                        Text(store.serverURLString)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .layoutPriority(1)
            }
            .padding(.vertical, 4)
        } else {
            let layout = stacked
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                : AnyLayout(HStackLayout(spacing: 12))
            layout {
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
