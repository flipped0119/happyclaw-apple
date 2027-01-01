import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens

/// 「设置」标签页：
/// - Sheet 嵌入态（`isEmbeddedInSheet == true`）统一采用原生单列宽敞 `NavigationStack` + `.hcGroupedListStyle()`
///   + `.hcReadableDetailMargins()`（约 580pt 居中舒适阅读宽度），绝不挂载 `NavigationSplitView`（保留 FLP-499
///   防 iOS 27 `UISplitViewController._solveLayout` 死循环 OOM 底线），也不再使用自定义双栏拼贴（FLP-505）。
/// - 独立展示态仅在常规宽且实测容器宽 >= 640pt 时使用 `NavigationSplitView`，其余强制单列 `NavigationStack`。
struct PlatformHubView: View {
    enum EffectiveLayoutMode: Equatable, Sendable {
        case singleStack
        case splitView
    }

    /// Comfortable centered readable width inside an embedded Settings Sheet (540–600pt target).
    static let sheetReadableMaxContentWidth: CGFloat = 580

    /// Platform default forbidding UIKit `UISplitViewController` / `NavigationSplitView` everywhere on
    /// iOS/iPadOS/Duo to eliminate iOS 27.3.1 `_UISplitViewControllerAdaptiveImpl._solveLayout` 4 GB loops (FLP-502).
    nonisolated static var defaultForbidsSplitView: Bool {
        #if canImport(UIKit)
        true
        #else
        false
        #endif
    }

    /// Resolves the actual container mounted by `PlatformHubView` (FLP-505 / FLP-502):
    /// - Sheet-embedded Settings AND all UIKit (`forbidsSplitView == true`) paths ALWAYS use single-column
    ///   `NavigationStack` (zero `NavigationSplitView` / `UISplitViewController` anywhere on iOS/iPadOS/Duo).
    /// - macOS standalone Settings retains `NavigationSplitView` on regular containers `>= 640pt`.
    nonisolated static func effectiveLayoutMode(
        isEmbeddedInSheet: Bool,
        isRegularWidth: Bool,
        containerWidth: CGFloat,
        forbidsSplitView: Bool = defaultForbidsSplitView
    ) -> EffectiveLayoutMode {
        guard !isEmbeddedInSheet, !forbidsSplitView else { return .singleStack }
        let policyMode = HCShellChromePolicy.platformHubLayoutMode(
            isEmbeddedInSheet: false,
            isRegularWidth: isRegularWidth,
            containerWidth: containerWidth
        )
        return policyMode == .splitView ? .splitView : .singleStack
    }

    nonisolated static func resolvedTwoColumnState(
        isEmbeddedInSheet: Bool,
        isRegularWidth: Bool,
        measuredWidth: CGFloat,
        forbidsSplitView: Bool = defaultForbidsSplitView
    ) -> Bool? {
        if isEmbeddedInSheet || forbidsSplitView { return false }
        return HCShellChromePolicy.resolvedPlatformTwoColumnState(
            isEmbeddedInSheet: false,
            isRegularWidth: isRegularWidth,
            measuredWidth: measuredWidth
        )
    }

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

    private var layoutMode: EffectiveLayoutMode {
        Self.effectiveLayoutMode(
            isEmbeddedInSheet: isEmbeddedInSheet,
            isRegularWidth: isRegularWidth,
            containerWidth: measuredWidth
        )
    }

    private var resolvedTwoColumnLayout: Bool? {
        Self.resolvedTwoColumnState(
            isEmbeddedInSheet: isEmbeddedInSheet,
            isRegularWidth: isRegularWidth,
            measuredWidth: measuredWidth
        )
    }

    private var readableMaxContentWidth: CGFloat {
        isEmbeddedInSheet
            ? Self.sheetReadableMaxContentWidth
            : HCReadableDetailMarginsPolicy.maxContentWidth
    }

    var body: some View {
        @Bindable var bindableScene = scene

        Group {
            #if canImport(UIKit)
            NavigationStack(path: $bindableScene.platformPath) {
                hubCompactList
                    .hcReadableDetailMargins(maxContentWidth: readableMaxContentWidth)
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
                            .toolbar(.hidden, for: .tabBar)
                    }
            }
            #else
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
            switch layoutMode {
            case .singleStack:
                NavigationStack(path: $bindableScene.platformPath) {
                    hubCompactList
                        .hcReadableDetailMargins(maxContentWidth: readableMaxContentWidth)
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
                        }
                }
            case .splitView:
                NavigationSplitView {
                    hubSplitList(selection: splitSelectionBinding)
                        .navigationSplitViewColumnWidth(min: 270, ideal: 310, max: 380)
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
                VStack(alignment: .leading, spacing: 3) {
                    Text(store.currentUser?.displayName ?? store.currentUser?.username ?? "HappyClaw")
                        .hcFont(.title, weight: .semibold)
                        .lineLimit(stacked ? 3 : 1)
                    Text(store.serverURLString)
                        .hcFont(.caption)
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
            Text(entry.title)
                .hcFont(.meta, weight: .medium)
                .foregroundStyle(palette.textPrimary)
                .lineLimit(1)
            Spacer(minLength: 8)
            if let badge = badgeCount(for: entry.destination) {
                Text(badge)
                    .hcFont(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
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
            .hcReadableDetailMargins(maxContentWidth: readableMaxContentWidth)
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
