import SwiftUI
import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Quantized root shell geometry metrics derived from a single `.onGeometryChange` pass so
/// Stage Manager / split-screen resizing never triggers per-pixel root view redraws.
struct ShellLayoutMetrics: Equatable, Sendable {
    let posture: HCDuoWindowPosture
    let wideWindowConflict: Bool
    let sidebarWidth: HCShellChromePolicy.ColumnWidth
    /// Quantized fixed sidebar width for UIKit `NavigationSplitView` (no min/max range, FLP-499).
    let fixedUIKitSidebarWidth: CGFloat
    /// True when a regular window is narrower than `inspectorSidebarProtectionWidthThreshold` (1100pt),
    /// signaling that opening the trailing Inspector must collapse the leading sidebar.
    let protectsInspectorSpace: Bool
    /// True when a regular window is narrower than `HCDuoFoldPosturePolicy.standardCreaseWidthThreshold` (720pt),
    /// selecting tighter physical crease safe insets in Book Posture.
    let usesCompactCreaseInset: Bool

    static func initial(isiPadOnMac: Bool) -> Self {
        let width = HCShellChromePolicy.sidebarColumnWidth(isiPadOnMac: isiPadOnMac)
        return ShellLayoutMetrics(
            posture: .compact,
            wideWindowConflict: false,
            sidebarWidth: width,
            fixedUIKitSidebarWidth: HCShellChromePolicy.fixedUIKitSidebarColumnWidth(sidebarWidth: width),
            protectsInspectorSpace: false,
            usesCompactCreaseInset: false
        )
    }

    static func resolve(
        size: CGSize,
        isRegularWidth: Bool,
        isiPadOnMac: Bool,
        previous: Self?
    ) -> Self {
        let posture = HCDuoAdaptiveLayoutPolicy.quantizedPosture(
            size: size,
            isRegularWidth: isRegularWidth,
            previous: previous?.posture
        )
        let conflict = isRegularWidth && HCDuoAdaptiveLayoutPolicy.wideWindowConflict(
            size: size,
            previous: previous?.wideWindowConflict ?? false
        )
        let sidebarWidth = HCShellChromePolicy.sidebarColumnWidth(
            isiPadOnMac: isiPadOnMac,
            containerWidth: size.width
        )
        let fixedSidebarWidth = HCShellChromePolicy.fixedUIKitSidebarColumnWidth(
            sidebarWidth: sidebarWidth,
            containerWidth: isiPadOnMac ? nil : size.width
        )
        let protectsInspector = isRegularWidth
            && size.width.isFinite
            && size.width > 0
            && size.width < HCDuoAdaptiveLayoutPolicy.inspectorSidebarProtectionWidthThreshold
        let compactCrease = isRegularWidth
            && size.width.isFinite
            && size.width > 0
            && size.width < HCDuoFoldPosturePolicy.standardCreaseWidthThreshold
        return ShellLayoutMetrics(
            posture: posture,
            wideWindowConflict: conflict,
            sidebarWidth: sidebarWidth,
            fixedUIKitSidebarWidth: fixedSidebarWidth,
            protectsInspectorSpace: protectsInspector,
            usesCompactCreaseInset: compactCrease
        )
    }
}

/// The single unified `NavigationSplitView` shell for ALL regular-width UIKit windows
/// (iPad full screen / portrait / landscape / split view / Stage Manager + unfolded iPhone Duo).
///
/// - Left sidebar: unified conversation list + bottom `[Avatar · 设置 · Menu]` row.
/// - Collapsing the sidebar (`chatSplitVisibility == .detailOnly`) returns 100% width to the detail
///   canvas with zero 56pt leading rail, keeping only the native top-leading sidebar toggle button
///   and leading-edge swipe-to-expand gesture (FLP-498).
/// - Right detail: Chat (with trailing Inspector / Book Posture sheet overlay & detail push stack),
///   Agents, or Automations.
/// - Settings opens as a native large Sheet (`.hcLargeContentSheetSizing()`) over the live detail
///   so closing Settings returns immediately with zero scroll or composer draft loss.
struct UnifiedRegularSplitShell: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.hcToolbarVerticalEdge) private var toolbarVerticalEdge

    let layoutMetrics: ShellLayoutMetrics

    @State private var preferredCompactColumn: NavigationSplitViewColumn = .detail
    @State private var lastDetailSection: AppTab = .chat
    @State private var sectionHistory: HCSectionKeepAlivePolicy?
    @State private var duoHingeState: HCDuoHingeState = .unavailable
    @State private var lastHingeSampleUptime: TimeInterval?
    @State private var committedBookPosture = false
    @State private var activeFoldBlurRadius: CGFloat = 0
    @State private var foldBlurSettleTask: Task<Void, Never>?
    @State private var bookPostureReconcileTask: Task<Void, Never>?
    @State private var interactiveSidebarWidth: CGFloat?
    @State private var isDrawerInteractivelyRevealing = false
    @State private var modalProbe = HCDuoWindowModalProbeBox()
    /// Launch arguments apply once per process.
    @MainActor private static var didApplyLaunchArgs = false

    private var activeRoute: HCAdaptiveNavigationPolicy.ChatRouteKey? {
        guard let ws = scene.selectedWorkspaceJid, let sid = scene.selectedSessionId else { return nil }
        return .init(workspaceJid: ws, sessionId: sid)
    }

    private var splitContext: HCDuoAdaptiveLayoutPolicy.SplitContext {
        .init(posture: layoutMetrics.posture, selection: activeRoute)
    }

    private var activeDetailSection: AppTab {
        HCShellChromePolicy.regularDetailSection(for: scene.selectedTab, lastDetailSection: lastDetailSection)
    }

    private var wantsBookPosture: Bool {
        HCDuoAdaptiveLayoutPolicy.isBookPosture(
            posture: layoutMetrics.posture,
            hingeState: duoHingeState,
            inspectorPresented: scene.inspectorPresented,
            protectsInspectorSpace: layoutMetrics.protectsInspectorSpace
        )
    }

    private var isBookPosture: Bool {
        committedBookPosture
    }

    private var effectiveSidebarIdealWidth: CGFloat {
        guard let interactiveSidebarWidth, interactiveSidebarWidth.isFinite else {
            return layoutMetrics.fixedUIKitSidebarWidth
        }
        return HCShellChromePolicy.fixedUIKitSidebarColumnWidth(
            sidebarWidth: layoutMetrics.sidebarWidth,
            interactiveWidth: interactiveSidebarWidth
        )
    }

    private var isSidebarCollapsed: Bool {
        !isBookPosture && scene.hasConfiguredChatSplitVisibility && scene.chatSplitVisibility == .detailOnly
    }

    private var showsCollapsedExpandButton: Bool {
        HCShellChromePolicy.showsCollapsedSidebarExpandButton(
            isSidebarCollapsed: isSidebarCollapsed,
            activeDetailSection: activeDetailSection,
            chatDetailDepth: scene.chatDetailPath.count,
            agentsDetailDepth: scene.agentsCompactPath.count,
            automationsDetailDepth: scene.automationsPath.count
        )
    }

    private var usesChatToolbarExpandButton: Bool {
        #if canImport(UIKit)
        showsCollapsedExpandButton
            && HCDuoHomeLayoutPolicy.usesChatToolbarExpandButton(
                hasVerticalToolbar: toolbarVerticalEdge != nil,
                isChatSection: activeDetailSection == .chat
            )
        #else
        false
        #endif
    }

    private var showsOverlayCollapsedExpandButton: Bool {
        showsCollapsedExpandButton && !usesChatToolbarExpandButton
    }

    var body: some View {
        @Bindable var bindableScene = scene
        let policy = HCSectionKeepAlivePolicy(selected: activeDetailSection, previous: sectionHistory)
        let inspectorPresentationMode = HCDuoAdaptiveLayoutPolicy.regularInspectorPresentationMode(
            isBookPosture: isBookPosture,
            protectsInspectorSpace: layoutMetrics.protectsInspectorSpace
        )
        let showsInspectorSheet = HCDuoAdaptiveLayoutPolicy.showsBookInspectorSheet(
            isBookPosture: isBookPosture,
            protectsInspectorSpace: layoutMetrics.protectsInspectorSpace,
            activeDetailSection: activeDetailSection,
            inspectorPresented: scene.inspectorPresented
        )

        Group {
            #if canImport(UIKit)
            let crease = HCDuoAdaptiveLayoutPolicy.creaseInsets(
                isBookPosture: isBookPosture,
                containerWidth: layoutMetrics.usesCompactCreaseInset ? 680 : 960
            )
            let homeConfig = HCDuoHomeController.Configuration(
                isBookPosture: isBookPosture,
                isSidebarCollapsed: isSidebarCollapsed,
                preferredPrimaryColumnWidth: effectiveSidebarIdealWidth,
                minPrimaryColumnWidth: HCDuoHomeLayoutPolicy.defaultMinColumnWidth,
                maxPrimaryColumnWidth: HCDuoHomeLayoutPolicy.defaultMaxColumnWidth,
                creaseInsets: crease
            )
            HCDuoHomeHost(
                store: store,
                scene: scene,
                primary: NavigationStack {
                    sidebarColumn(isBookMode: isBookPosture)
                },
                secondary: detailColumn(policy: policy),
                configuration: homeConfig,
                modalProbe: modalProbe,
                onHingeStateChange: { next in
                    handleHingeStateChange(next)
                },
                onSidebarCollapsedChange: { collapsed in
                    syncSidebarCollapsedFromContainer(collapsed)
                },
                onDrawerInteractiveRevealChange: { revealing in
                    if isDrawerInteractivelyRevealing != revealing {
                        isDrawerInteractivelyRevealing = revealing
                    }
                    if revealing {
                        scene.conversationFeedModel?.setSidebarVisible(true)
                    }
                }
            )
            .ignoresSafeArea()
            #else
            standardSplitShell(policy: policy)
            #endif
        }
        .overlay(alignment: .topLeading) {
            if showsOverlayCollapsedExpandButton {
                collapsedSidebarExpandButton
                    .padding(.leading, HCDuoHomeLayoutPolicy.collapsedSidebarButtonLeadingPadding)
                    .padding(
                        .top,
                        HCDuoHomeLayoutPolicy.collapsedSidebarButtonTopPadding(
                            hasVerticalToolbar: toolbarVerticalEdge != nil
                        )
                    )
                    .transition(.opacity)
            }
        }
        .overlay {
            // FLP-498: zero stationary offscreen `.blur(radius:)` layer on the root split view;
            // mount a lightweight translucent veil strictly during active angular-velocity fold frames.
            let veilOpacity = HCDuoAdaptiveLayoutPolicy.foldTransitionVeilOpacity(
                blurRadius: activeFoldBlurRadius,
                reduceMotion: reduceMotion,
                reduceTransparency: reduceTransparency
            )
            if veilOpacity > 0.001 {
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .opacity(veilOpacity)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .transition(.opacity)
            }
        }
        .environment(\.hcDuoHingeState, duoHingeState)
        .environment(\.hcSidebarTransientState, scene.sidebarTransientState)
        .environment(\.hcSidebarModalsHoisted, true)
        .environment(\.chatRowUIState, scene.rowUIState)
        .trackSectionHistory(policy, history: $sectionHistory)
        .sheet(isPresented: Binding(
            get: { showsInspectorSheet },
            set: { presented in
                if inspectorPresentationMode == .sheetOverlay
                    && HCShellChromePolicy.section(for: activeDetailSection) == .chat {
                    scene.inspectorPresented = presented
                }
            }
        )) {
            SessionInspectorView(presentedAsSheet: true)
                .hcMediumOrLargeSheetDetents()
                .presentationDragIndicator(.visible)
                .hcAdaptiveSheetFrame(minWidth: 420, idealWidth: 480, minHeight: 520, idealHeight: 680)
        }
        .sheet(isPresented: $bindableScene.settingsSheetPresented) {
            PlatformHubView(
                isEmbeddedInSheet: true,
                onDismissSheet: { scene.settingsSheetPresented = false }
            )
            .hcLargeContentSheetSizing()
        }
        .sheet(isPresented: $bindableScene.chatInboxPresented) {
            NavigationStack {
                PendingInboxView()
                    .hcReadableDetailMargins()
                    .toolbar {
                        HCSheetClose(id: "chat-inbox-close", doneOnMac: true) {
                            scene.chatInboxPresented = false
                        }
                    }
            }
            .hcLargeContentSheetSizing()
        }
        .onAppear {
            scene.isCompactConversationListRoot = false
            #if canImport(UIKit)
            modalProbe.onWindowChanged = { [weak scene] window in
                scene?.hostWindow = window
            }
            if let window = modalProbe.window {
                scene.hostWindow = window
            }
            #endif
            scene.seedSelectionSynchronouslyIfPossible()
            reconcileSelectedTabForRegular(from: scene.selectedTab, to: scene.selectedTab)
            enforceInspectorSidebarProtectionIfNeeded()
            reconcileBookPosture()
        }
        .onChange(of: wantsBookPosture, initial: true) { _, _ in
            reconcileBookPosture()
        }
        .onChange(of: scene.voiceDictation.isBusyOrActive, initial: true) { _, _ in
            reconcileBookPosture()
        }
        .onChange(of: store.isChatKeyboardActive, initial: true) { _, _ in
            reconcileBookPosture()
        }
        .onChange(of: scene.selectedTab) { oldTab, newTab in
            reconcileSelectedTabForRegular(from: oldTab, to: newTab)
        }
        .onChange(of: scene.activeSessionKey) { _, _ in
            if !scene.chatDetailPath.isEmpty {
                scene.chatDetailPath = []
            }
            if scene.inspectorPresented {
                scene.inspectorPresented = false
            }
        }
        .onChange(of: scene.openChatDetailTrigger) { _, _ in
            if scene.settingsSheetPresented {
                scene.settingsSheetPresented = false
            }
            if scene.chatInboxPresented {
                scene.chatInboxPresented = false
            }
            if scene.inspectorPresented {
                scene.inspectorPresented = false
            }
            // Picking a conversation dismisses the floating overlay drawer so the full-width chat canvas is clear.
            #if canImport(UIKit)
            if !isBookPosture, scene.chatSplitVisibility != .detailOnly {
                collapseSidebar()
            }
            #else
            if !isBookPosture,
               layoutMetrics.posture == .tallRegular,
               scene.chatSplitVisibility != .detailOnly {
                collapseSidebar()
            }
            #endif
        }
        .onChange(of: scene.inspectorPresented) { _, _ in
            enforceInspectorSidebarProtectionIfNeeded()
        }
        .onChange(of: scene.chatSplitVisibility) { oldVisibility, newVisibility in
            if oldVisibility == .detailOnly && newVisibility != .detailOnly {
                dismissInspectorForSidebarExpansionIfNeeded()
            }
        }
        .onChange(of: layoutMetrics.protectsInspectorSpace) { _, _ in
            enforceInspectorSidebarProtectionIfNeeded()
        }
        .onChange(of: splitContext, initial: true) { old, new in
            if let update = HCDuoAdaptiveLayoutPolicy.splitVisibilityUpdate(
                from: old,
                to: new,
                hasConfiguredVisibility: scene.hasConfiguredChatSplitVisibility
            ) {
                let firstSeed = !scene.hasConfiguredChatSplitVisibility
                scene.hasConfiguredChatSplitVisibility = true
                if firstSeed || scene.chatSplitVisibility != update {
                    scene.chatSplitVisibility = update
                }
            }
            enforceInspectorSidebarProtectionIfNeeded()
        }
        .task {
            guard !Self.didApplyLaunchArgs else { return }
            Self.didApplyLaunchArgs = true
            let args = ProcessInfo.processInfo.arguments
            if args.contains("--open-inspector") {
                scene.inspectorPresented = true
            }
        }
        .onDisappear {
            foldBlurSettleTask?.cancel()
            foldBlurSettleTask = nil
            bookPostureReconcileTask?.cancel()
            bookPostureReconcileTask = nil
            lastHingeSampleUptime = nil
            activeFoldBlurRadius = 0
        }
    }

    #if !canImport(UIKit)
    @ViewBuilder
    private func standardSplitShell(policy: HCSectionKeepAlivePolicy) -> some View {
        @Bindable var bindableScene = scene
        NavigationSplitView(
            columnVisibility: $bindableScene.chatSplitVisibility,
            preferredCompactColumn: $preferredCompactColumn
        ) {
            sidebarColumn(isBookMode: false)
                .navigationSplitViewColumnWidth(
                    min: layoutMetrics.sidebarWidth.min,
                    ideal: effectiveSidebarIdealWidth,
                    max: layoutMetrics.sidebarWidth.max
                )
        } detail: {
            detailColumn(policy: policy)
        }
        .navigationSplitViewStyle(.balanced)
    }
    #endif

    /// Single floating 44pt native `.glass` circular `sidebar.leading` button shown in the top-leading
    /// safe area when the regular overlay drawer is collapsed (`.detailOnly`) — zero 56pt vertical rail (FLP-498 / FLP-502).
    private var collapsedSidebarExpandButton: some View {
        Button {
            HCHaptics.light()
            expandSidebar()
        } label: {
            Image(systemName: HCDuoHomeLayoutPolicy.sidebarToggleSymbolName)
                .hcScaledFont(size: 16, weight: .medium)
                .foregroundStyle(palette.textPrimary)
                .frame(width: 24, height: 24)
        }
        .hcNativeGlassButtonStyle(prominent: false, shape: .circle)
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
        .help("展开侧边栏")
        .accessibilityLabel("显示边栏")
        .accessibilityIdentifier("collapsed-rail-expand")
    }

    @ViewBuilder
    private func sidebarColumn(isBookMode: Bool) -> some View {
        let collapseAction: HCSidebarCollapseAction? = isBookMode
            ? nil
            : HCSidebarCollapseAction { [scene] in
                scene.hasConfiguredChatSplitVisibility = true
                scene.chatSplitVisibility = .detailOnly
            }
        WorkspaceSessionSidebarView(
            preferredCompactColumn: $preferredCompactColumn,
            onOpenCompactSession: nil
        )
        .environment(\.hcIsSidebarVisible, isBookMode || !isSidebarCollapsed || isDrawerInteractivelyRevealing)
        #if canImport(UIKit)
        .environment(\.hcSidebarCollapseAction, collapseAction)
        .toolbarVisibility(.hidden, for: .navigationBar)
        .containerBackground(
            isBookMode ? AnyShapeStyle(palette.groupedBackground) : AnyShapeStyle(Color.clear),
            for: .navigation
        )
        #endif
        .hcSafeAreaBar(edge: .bottom, spacing: 0) {
            UnifiedSidebarFooterRow(
                activeSection: activeDetailSection,
                onSelectSection: { selectDetailSection($0) },
                onOpenInbox: { scene.openInbox() },
                onOpenSettings: { scene.settingsSheetPresented = true }
            )
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
    }

    /// Retains visited regular detail sections (especially Chat's UIKit message collection,
    /// scroll offset, and composer state) mounted across Agents / Automations switches via
    /// `HCSectionStack`, while keeping inactive sections disabled and accessibility-hidden.
    @ViewBuilder
    private func detailColumn(policy: HCSectionKeepAlivePolicy) -> some View {
        HCSectionStack(policy: policy) { tab in
            detailSectionView(for: tab)
        }
    }

    @ViewBuilder
    private func detailSectionView(for tab: AppTab) -> some View {
        @Bindable var bindableScene = scene
        let usesTrailingInspector = HCDuoAdaptiveLayoutPolicy.regularInspectorPresentationMode(
            isBookPosture: isBookPosture,
            protectsInspectorSpace: layoutMetrics.protectsInspectorSpace
        ) == .trailingColumn
        switch tab {
        case .chat, .workspaces, .platform:
            let expandAction: HCSidebarCollapseAction? = usesChatToolbarExpandButton
                ? HCSidebarCollapseAction { [scene] in
                    scene.hasConfiguredChatSplitVisibility = true
                    scene.chatSplitVisibility = .all
                }
                : nil
            let chatStack = NavigationStack(path: $bindableScene.chatDetailPath) {
                ChatFeatureView()
                    .environment(\.hcCollapsedSidebarExpandAction, expandAction)
                    .navigationDestination(for: HCRegularChatDetailRoute.self) { route in
                        switch route {
                        case let .workItem(id):
                            RegularChatWorkItemDetailHost(workItemID: id)
                        }
                    }
            }
            #if canImport(UIKit)
            // Keep `chatStack` at a fixed structural position in `HStack` so crossing the 1100pt
            // threshold (e.g. rotating an 11" iPad 834pt ⇄ 1194pt) never destroys `ChatFeatureView`
            // coordinators or focus, while completely avoiding SwiftUI `.inspector(isPresented:)` on
            // UIKit so Duo / Book Posture reparenting can never spontaneously present an inspector (FLP-553).
            let showsTrailingColumn = usesTrailingInspector && scene.inspectorPresented
            HStack(spacing: 0) {
                chatStack
                if showsTrailingColumn {
                    Divider()
                        .ignoresSafeArea()
                    SessionInspectorView()
                        .frame(width: 300)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .animation(
                HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion),
                value: showsTrailingColumn
            )
            #else
            chatStack
                .inspector(isPresented: Binding(
                    get: { usesTrailingInspector && scene.inspectorPresented },
                    set: { presented in
                        if usesTrailingInspector {
                            scene.inspectorPresented = presented
                        }
                    }
                )) {
                    if usesTrailingInspector && scene.inspectorPresented {
                        SessionInspectorView()
                            .inspectorColumnWidth(min: 260, ideal: 300, max: 360)
                    }
                }
            #endif
        case .agents:
            AgentsFeatureView(embeddedInUnifiedSplit: true)
        case .automations:
            AutomationsFeatureView()
        }
    }

    private func selectDetailSection(_ tab: AppTab) {
        let normalized = HCShellChromePolicy.section(for: tab)
        if normalized == .platform {
            scene.settingsSheetPresented = true
            return
        }
        lastDetailSection = normalized
        if scene.settingsSheetPresented {
            scene.settingsSheetPresented = false
        }
        scene.selectedTab = normalized
        #if canImport(UIKit)
        if !isBookPosture, scene.chatSplitVisibility != .detailOnly {
            collapseSidebar()
        }
        #endif
    }

    private func reconcileSelectedTabForRegular(from oldTab: AppTab, to newTab: AppTab) {
        let next = HCShellChromePolicy.reconcileRegularTabChange(
            from: oldTab,
            to: newTab,
            lastDetailSection: lastDetailSection,
            settingsSheetPresented: scene.settingsSheetPresented
        )
        lastDetailSection = next.nextLastDetailSection
        if scene.settingsSheetPresented != next.nextSettingsSheetPresented {
            scene.settingsSheetPresented = next.nextSettingsSheetPresented
        }
        if scene.selectedTab != next.nextSelectedTab {
            if next.nextSettingsSheetPresented {
                scene.applyRegularSettingsTabRedirect(next.nextSelectedTab)
            } else {
                scene.selectedTab = next.nextSelectedTab
            }
        }
    }

    private func collapseSidebar() {
        scene.hasConfiguredChatSplitVisibility = true
        scene.chatSplitVisibility = .detailOnly
    }

    private func expandSidebar() {
        dismissInspectorForSidebarExpansionIfNeeded()
        scene.hasConfiguredChatSplitVisibility = true
        scene.chatSplitVisibility = .all
    }

    private func syncSidebarCollapsedFromContainer(_ collapsed: Bool) {
        if collapsed {
            if !scene.hasConfiguredChatSplitVisibility || scene.chatSplitVisibility != .detailOnly {
                collapseSidebar()
            }
        } else if !scene.hasConfiguredChatSplitVisibility || scene.chatSplitVisibility == .detailOnly {
            expandSidebar()
        }
    }

    private func handleHingeStateChange(_ next: HCDuoHingeState) {
        let previous = duoHingeState
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = lastHingeSampleUptime.map { now - $0 } ?? 0
        duoHingeState = next
        lastHingeSampleUptime = now
        reconcileBookPosture()
        let targetBlur = HCDuoAdaptiveLayoutPolicy.motionFoldTransitionBlurRadius(
            previous: previous,
            current: next,
            elapsedSeconds: elapsed,
            reduceMotion: reduceMotion,
            reduceTransparency: reduceTransparency
        )
        foldBlurSettleTask?.cancel()
        foldBlurSettleTask = nil
        if activeFoldBlurRadius != targetBlur {
            withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                activeFoldBlurRadius = targetBlur
            }
        }
        guard targetBlur > 0.01 else { return }
        foldBlurSettleTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(280))
            } catch {
                return
            }
            if activeFoldBlurRadius != 0 {
                withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                    activeFoldBlurRadius = 0
                }
            }
            foldBlurSettleTask = nil
        }
    }

    private func reconcileBookPosture() {
        modalProbe.latestDesiredBookPosture = wantsBookPosture
        modalProbe.isVoiceDictationActive = scene.voiceDictation.isBusyOrActive
        let next = modalProbe.resolvedNextPosture(currentBookPosture: committedBookPosture)
        if committedBookPosture != next {
            committedBookPosture = next
        }
        if committedBookPosture == modalProbe.latestDesiredBookPosture {
            bookPostureReconcileTask?.cancel()
            bookPostureReconcileTask = nil
            return
        }
        guard bookPostureReconcileTask == nil else { return }
        let probe = modalProbe
        bookPostureReconcileTask = Task { @MainActor in
            defer { bookPostureReconcileTask = nil }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(250))
                } catch {
                    return
                }
                let resolved = probe.resolvedNextPosture(currentBookPosture: committedBookPosture)
                if committedBookPosture != resolved {
                    committedBookPosture = resolved
                }
                if committedBookPosture == probe.latestDesiredBookPosture {
                    return
                }
            }
        }
    }

    private func dismissInspectorForSidebarExpansionIfNeeded() {
        guard !isBookPosture, layoutMetrics.protectsInspectorSpace, scene.inspectorPresented else { return }
        scene.inspectorPresented = false
    }

    /// Codex Resizability P1 #1: when container width is below 1100pt and the Inspector opens in
    /// flat split view, auto-collapse the leading sidebar so the chat column keeps >= 400pt.
    /// Book Posture overlays Inspector as a sheet instead, leaving both panes intact.
    private func enforceInspectorSidebarProtectionIfNeeded() {
        guard !isBookPosture,
              layoutMetrics.protectsInspectorSpace,
              scene.inspectorPresented,
              scene.chatSplitVisibility != .detailOnly else { return }
        scene.hasConfiguredChatSplitVisibility = true
        scene.chatSplitVisibility = .detailOnly
    }
}

/// Pushed Work Item detail host for regular-width Chat detail stacks (avoids small centered sheets).
private struct RegularChatWorkItemDetailHost: View {
    @Environment(SceneSession.self) private var scene
    let workItemID: String

    var body: some View {
        let workItemsStore = scene.accountSession?.workItemsStore
        let item = workItemsStore?.detailsByID[workItemID] ?? workItemsStore?.item(id: workItemID)
        Group {
            if let item {
                WorkItemDetailView(original: item) {
                    scene.chatDetailPath = []
                }
            } else {
                ProgressView("正在加载工作项详情…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: workItemID) {
            await scene.accountSession?.loadWorkItem(id: workItemID)
        }
    }
}
