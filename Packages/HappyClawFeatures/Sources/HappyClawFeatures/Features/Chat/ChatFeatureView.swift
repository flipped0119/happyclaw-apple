import SwiftUI
import HappyClawChatUI
#if canImport(UIKit)
import UIKit
#endif
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit
import HappyClawFeatureSupport

struct ChatFeatureView: View {
    @Environment(AppStore.self) var store
    @Environment(SceneSession.self) var scene
    @Environment(\.hcPalette) var palette
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Environment(\.hcToolbarVerticalEdge) var toolbarVerticalEdge
    @Environment(\.hcDuoHingeState) var duoHingeState
    @Environment(\.hcSidebarTransientState) var shellTransientState
    #if canImport(UIKit)
    @Environment(\.horizontalSizeClass) var horizontalSizeClass
    #endif

    typealias ScrollBottomBucket = HCChatScrollPolicy.BottomBucket

    struct SearchJumpRequest: Equatable {
        let messageId: String
        let nonce: Int
    }

    /// Visible viewport slice (content coords), quantized by HCChatScrollPolicy.visibleBandQuantum (RFC-0003 P0-4).
    typealias VisibleBand = ChatVisibleBand

    /// Holds the reference-type chat coordinators behind a single `private` `@State` box so
    /// SwiftUI's `@State` macro defers allocation lazily instead of heap-allocating instances on
    /// every parent re-initialization of `ChatFeatureView`.
    @MainActor
    private final class Coordinators {
        let scroll = ChatScrollController()
        let viewport = SwiftUIChatViewportAdapter()
        let tableViewport = TableChatViewportAdapter()
        let rowPin = ChatRowPin()
        let collectionViewport = CollectionChatViewportAdapter()
        let compactFloating = HCCompactFloatingController()
        #if canImport(UIKit)
        let windowBox = WeakWindowBox()
        let dockInsetBridge = ChatFloatingDockInsetBridge()
        #endif
        var lastContainerSize: CGSize = .zero
        var searchJumpInFlightUntil: ContinuousClock.Instant?
        var pendingTabletopSearchMatchRestore: ChatTabletopSearchMatchRestore?
    }

    #if canImport(UIKit)
    /// Non-reactive reference box capturing the local scene `UIWindow` and anchor view so
    /// multi-window keyboard geometry conversion and window-bounds posture observation never fall
    /// back to global key-window lookups or trigger unnecessary SwiftUI redraws.
    @MainActor
    final class WeakWindowBox {
        weak var window: UIWindow? {
            didSet {
                if oldValue !== window {
                    onWindowChanged?(window)
                }
            }
        }
        weak var anchorView: UIView?
        var onWindowChanged: ((UIWindow?) -> Void)?
        var onWindowBoundsChanged: ((CGSize?) -> Void)?
    }

    /// Imperative non-`@Observable` bridge syncing measured floating dock overlap directly into the
    /// live `ChatMessageCollectionView` (`contentInset.bottom`) without re-evaluating `ChatFeatureView.body`
    /// on keyboard animations or composer height transitions (Alma PM-409).
    @MainActor
    final class ChatFloatingDockInsetBridge {
        weak var collectionView: ChatMessageCollectionView?
        var onOverlapChangedForSwiftUI: ((CGFloat) -> Void)?
        private var listMaxY: CGFloat = 0
        private var dockMinY: CGFloat = 0
        private var lastAppliedOverlap: CGFloat = -1
        private var isDetachedForTabletop = false

        var currentOverlap: CGFloat {
            guard !isDetachedForTabletop, listMaxY > 0, dockMinY > 0 else { return 0 }
            return ChatCollectionBottomInset.overlap(listMaxY: listMaxY, dockMinY: dockMinY)
        }

        func setDetachedForTabletop(_ detached: Bool) {
            guard isDetachedForTabletop != detached else { return }
            isDetachedForTabletop = detached
            applyIfNeeded()
        }

        func attach(_ view: ChatMessageCollectionView) {
            collectionView = view
            let overlap = currentOverlap
            lastAppliedOverlap = overlap
            view.updateBottomDockOverlap(overlap)
        }

        func updateListMaxY(_ maxY: CGFloat) {
            guard maxY.isFinite, maxY > 0, abs(listMaxY - maxY) > 0.5 else { return }
            listMaxY = maxY
            applyIfNeeded()
        }

        func updateDockMinY(_ minY: CGFloat) {
            guard minY.isFinite, minY > 0, abs(dockMinY - minY) > 0.5 else { return }
            dockMinY = minY
            applyIfNeeded()
        }

        private func applyIfNeeded() {
            let overlap = currentOverlap
            guard abs(lastAppliedOverlap - overlap) > 0.5 else { return }
            lastAppliedOverlap = overlap
            collectionView?.updateBottomDockOverlap(overlap)
            onOverlapChangedForSwiftUI?(overlap)
        }
    }
    #endif

    @State private var coordinators = Coordinators()
    /// Owns every programmatic movement of the list; the view only forwards events to it.
    var scroll: ChatScrollController { coordinators.scroll }
    var viewport: SwiftUIChatViewportAdapter { coordinators.viewport }
    /// The Mac table engine's adapter (`HCChatListEnginePolicy`); idle on other platforms.
    var tableViewport: TableChatViewportAdapter { coordinators.tableViewport }
    /// Window-scoped row disclosure/fold state owned by `SceneSession` so Compact⇄Regular and
    /// Book Posture swaps preserve expanded code blocks, traces, and `<details>` (FLP-495).
    var rowUIState: ChatRowUIStateStore { scene.rowUIState }
    var rowPin: ChatRowPin { coordinators.rowPin }
    /// Adapter of the `UICollectionView` list engine (`HCChatListEnginePolicy`).
    var collectionViewport: CollectionChatViewportAdapter { coordinators.collectionViewport }
    var compactFloating: HCCompactFloatingController { coordinators.compactFloating }
    #if canImport(UIKit)
    var windowBox: WeakWindowBox { coordinators.windowBox }
    var dockInsetBridge: ChatFloatingDockInsetBridge { coordinators.dockInsetBridge }
    #endif
    var lastMeasuredContainerSize: CGSize {
        get { coordinators.lastContainerSize }
        nonmutating set { coordinators.lastContainerSize = newValue }
    }
    var searchJumpInFlightUntil: ContinuousClock.Instant? {
        get { coordinators.searchJumpInFlightUntil }
        nonmutating set { coordinators.searchJumpInFlightUntil = newValue }
    }
    var pendingTabletopSearchMatchRestore: ChatTabletopSearchMatchRestore? {
        get { coordinators.pendingTabletopSearchMatchRestore }
        nonmutating set { coordinators.pendingTabletopSearchMatchRestore = newValue }
    }

    @State var isContentUnderTopBar = false
    /// Top safe-area clearance captured outside `ChatCollectionList`'s `.ignoresSafeArea(.container, edges: .top)`
    /// so SwiftUI `.safeAreaBar(edge: .top)` insets never collapse to 0 inside `UICollectionView`.
    @State var collectionTopSafeAreaInset: CGFloat = 0
    /// Quantized Duo Tabletop geometry & committed posture state (FLP-514).
    @State var tabletopGeometry: ChatTabletopGeometrySnapshot = .unmeasured
    @State var isTabletopPostureActive = false
    @State var tabletopOuterTopSafeArea: CGFloat = 0
    @State var tabletopOuterBottomSafeArea: CGFloat = 0
    // macOS only (`macOnlyHeight`): iOS keeps these at 0 and must not read them.
    @State var chatColumnHeight: CGFloat = 0
    @State var composerHeight: CGFloat = 0
    @State var lastAutoPaginatedOldestId: String?
    @State var renderWindow = ChatRenderWindow()
    /// 窗口变化后要执行的滚动：新行进入视图树之后 `scrollTo` 才找得到它们。
    @State var afterWindowChange: (() -> Void)?
    /// 打开会话时记住的阅读位置；窗口始终包含它，恢复位置时目标行已渲染。
    @State var renderTargetId: String?
    @State var fallbackSearchBarVisible = false
    @State var fallbackInChatSearchQuery = ""
    @State var cachedSearchMatchIds: [String] = []
    @State var activeSearchMatchMessageId: String?
    @State var fallbackActiveSearchMatchIndex = 0

    var isSearchBarVisible: Bool {
        get { shellTransientState?.inChatSearchVisible ?? fallbackSearchBarVisible }
        nonmutating set {
            if let shellTransientState {
                shellTransientState.inChatSearchVisible = newValue
            } else {
                fallbackSearchBarVisible = newValue
            }
        }
    }

    var inChatSearchQuery: String {
        get { shellTransientState?.inChatSearchQuery ?? fallbackInChatSearchQuery }
        nonmutating set {
            if let shellTransientState {
                shellTransientState.inChatSearchQuery = newValue
            } else {
                fallbackInChatSearchQuery = newValue
            }
        }
    }

    var activeSearchMatchIndex: Int {
        get { shellTransientState?.inChatSearchMatchIndex ?? fallbackActiveSearchMatchIndex }
        nonmutating set {
            if let shellTransientState {
                shellTransientState.inChatSearchMatchIndex = newValue
            } else {
                fallbackActiveSearchMatchIndex = newValue
            }
        }
    }

    var inChatSearchQueryBinding: Binding<String> {
        Binding(
            get: { inChatSearchQuery },
            set: { inChatSearchQuery = $0 }
        )
    }
    /// True only when a docked software keyboard physically overlaps the composer in THIS window
    /// (distinct from `isComposerFocused`, which is also true with an external hardware keyboard).
    @State var isSoftwareKeyboardCoveringComposer = false
    @State var isComposerFocused: Bool = false
    @State var liveTurn = ChatLiveTurnState()
    @State var loadingProjection = ChatSessionLoadingProjection()
    @State var rowAction: ChatRowAction?
    @State var freshRows = ChatFreshRows()
    @FocusState var isSearchFieldFocused: Bool

    init() {}

    /// Coordinate space of the scroll content, shared by the row extents and the visible band.
    nonisolated static let contentSpace = "chat-scroll-content"
    /// Shared coordinate space spanning the full-bleed scroll surface and floating bottom dock
    /// so `ChatFloatingDockInsetBridge` computes exact bottom overlap across keyboard transitions.
    nonisolated static let surfaceChromeSpace = "chat-surface-chrome"

    var isKeyboardActive: Bool {
        isComposerFocused || isSoftwareKeyboardCoveringComposer
    }

    var compactFloatingInputs: CompactFloatingChromeInputs {
        #if canImport(UIKit)
        let isCompact = horizontalSizeClass == .compact
        #else
        let isCompact = false
        #endif
        return compactFloating.inputs(
            preferenceEnabled: HCCompactFloatingChromeLaunchOverride.isPreferenceEnabled(
                storedPreference: scene.environment.preferences.appearance.compactFloatingChrome
            ),
            isCompactWidth: isCompact,
            hasActiveSession: scene.activeSessionKey != nil,
            isSearchBarVisible: isSearchBarVisible,
            hasVerticalSystemToolbar: toolbarVerticalEdge != nil,
            isFocused: isKeyboardActive
        )
    }

    var isCompactFloatingEligible: Bool { compactFloatingInputs.isEligible }
    var isCompactFloatingCollapsed: Bool { compactFloating.isCollapsed(for: compactFloatingInputs) }

    func handleCompactFloatingUserDrag(delta: CGFloat, userDragging: Bool) {
        if userDragging && delta == 0 {
            compactFloating.beginDrag()
            return
        }
        if !userDragging {
            compactFloating.endDrag()
            return
        }
        let inputs = compactFloatingInputs
        if compactFloating.recordDrag(delta: delta, userDragging: true, inputs: inputs) {
            if isComposerFocused { isComposerFocused = false }
        }
    }

    var isRegularWidth: Bool {
        #if canImport(UIKit)
        horizontalSizeClass == .regular
        #else
        true
        #endif
    }

    var composerHorizontalPadding: CGFloat {
        #if canImport(UIKit)
        if isRegularWidth {
            return HCReadingColumnPolicy.regularHorizontalPadding
        }
        return HCComposerLayoutPolicy.composerHorizontalPadding(
            isRegularWidth: false,
            hasVerticalSideToolbar: toolbarVerticalEdge != nil
        )
        #else
        return HCReadingColumnPolicy.regularHorizontalPadding
        #endif
    }

    /// macOS: an empty, idle session lifts the composer to the middle of the column (#189).
    nonisolated static func macOnlyHeight(_ proxy: GeometryProxy) -> CGFloat {
        HCReadingColumnPolicy.isMacPlatform ? proxy.size.height : 0
    }

    var centersComposer: Bool {
        // iOS never centres; returning early keeps this off the per-render dependency list.
        guard HCReadingColumnPolicy.isMacPlatform else { return false }
        return HCReadingColumnPolicy.centersComposer(
            isMac: HCReadingColumnPolicy.isMacPlatform,
            hasMessages: !scene.activeMessages.isEmpty,
            isLoading: isActiveSessionLoading,
            isStreaming: liveTurn.isVisible
        )
    }

    var centeredComposerLift: CGFloat {
        guard centersComposer else { return 0 }
        return HCReadingColumnPolicy.centeredComposerLift(containerHeight: chatColumnHeight, composerHeight: composerHeight)
    }

    var horizontalPadding: CGFloat {
        #if canImport(UIKit)
        if isRegularWidth { return HCReadingColumnPolicy.regularHorizontalPadding }
        // On iPhone Duo's 5.4" outer display with a vertical side toolbar, match the composer's 12pt leading edge.
        return toolbarVerticalEdge != nil ? 12 : 20
        #else
        return HCReadingColumnPolicy.regularHorizontalPadding
        #endif
    }

    /// Regular-width detail screens (iPad / unfolded Duo) keep the navigation bar pinned so the
    /// glass title capsule never collapses onto scrolled prose; only compact non-floating mode
    /// minimizes on scroll down.
    nonisolated static func toolbarMinimizationPolicy(
        isRegularWidth: Bool,
        isCompactFloatingEligible: Bool
    ) -> HCToolbarMinimizationPolicy {
        if isRegularWidth || isCompactFloatingEligible { return .never }
        return .onScrollDown
    }

    func requestSearchJump(to messageId: String) {
        // A long reply is split into several rows on both the iOS collection view and Mac table:
        // aim at the part row holding the hit, not only the reply's head.
        let query = inChatSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let message = scene.activeMessages.first { $0.id == messageId }
        let hitPart = message.map { ChatCollectionLayoutInput.searchHitPart(in: $0, query: query) } ?? 0
        // A hit in a long code block: open the block, so the line with the hit is shown (a
        // collapsed chunked block leaves out the chunk row that holds it).
        if let message, let key = ChatCollectionCodeFold.foldKey(
            forSearch: query, messageId: message.id, content: ChatCollectionLayoutInput.displayContent(for: message),
            rowsSplit: (surfaceEngine == .collectionView || surfaceEngine == .table) && ChatCollectionLayoutInput.splitsIntoParts(message)
        ) {
            let rowScope = ChatRowKeys.key(of: message.id, in: scene.activeMessages)
            rowUIState.setCode(ChatRowUIStateStore.key(scope: rowScope, part: key), true)
        }
        collectionViewport.focusPart(hitPart, ofMessage: messageId)
        tableViewport.focusPart(hitPart, ofMessage: messageId)
        updateRenderWindow({ $0.include(messageId, in: scene.activeMessages, sessionKey: scene.activeSessionKey) }) {
            searchJumpInFlightUntil = ContinuousClock.now + .milliseconds(ChatScrollController.jumpSettleDelayMs + ChatScrollController.jumpRetrySettleDelayMs)
            scroll.perform(.searchJump(messageId: messageId))
        }
    }


    var body: some View {
        let baseContent = chatContentVStack
            .navigationTitle(scene.selectedSession?.name ?? "HappyClaw")
        #if canImport(UIKit)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(horizontalSizeClass == .compact ? .hidden : .automatic, for: .tabBar)
            .toolbar(isCompactFloatingEligible ? .hidden : .automatic, for: .navigationBar)
        #else
            // macOS: the window draws the title itself (session name, then workspace and
            // connection state); clicking it opens the same actions as iOS's title button.
            .navigationSubtitle(HCMacWindowTitlePolicy.subtitle(
                workspaceName: scene.selectedWorkspace?.name,
                connected: store.wsConnected
            ))
            .toolbarTitleMenu { macTitleMenu }
        #endif
            // When hosted inside `UnifiedRegularSplitShell`, these scene-driven sheets (notably
            // `WorkspaceFilesBrowserSheet` with unsaved file drafts) are presented above the
            // Book Posture branch so hinge transitions never dismiss active editor sessions.
            .background {
                if shellTransientState == nil {
                    ChatShellSheetsHost(store: store, scene: scene)
                }
            }

        // Mac: plain toolbar glyphs like Mail and NetNewsWire, not one large glass capsule.
        applyingChatToolbar(to: baseContent)
    }

    /// Hoists `#available` out of `@ToolbarContentBuilder` to avoid Xcode 27.2 Release `-O`
    /// `ToolbarContentBuilder.buildLimitedAvailability` link failures (see `ChatTraceStyle.swift`).
    @ViewBuilder
    private func applyingChatToolbar<V: View>(to view: V) -> some View {
        let minimizationPolicy = Self.toolbarMinimizationPolicy(
            isRegularWidth: isRegularWidth,
            isCompactFloatingEligible: isCompactFloatingEligible
        )
        #if compiler(>=6.4)
        if #available(iOS 27.0, macOS 27.0, *) {
            view
                .hcToolbar(plainGlyphsOnMac: true) { chatToolbar27 }
                .hcToolbarMinimizationBehavior(minimizationPolicy)
        } else if #available(iOS 26.0, macOS 26.0, *) {
            view.hcToolbar(plainGlyphsOnMac: true) { chatToolbar26 }
        } else {
            view.hcToolbar(plainGlyphsOnMac: true) { chatToolbarLegacy }
        }
        #else
        if #available(iOS 26.0, macOS 26.0, *) {
            view.hcToolbar(plainGlyphsOnMac: true) { chatToolbar26 }
        } else {
            view.hcToolbar(plainGlyphsOnMac: true) { chatToolbarLegacy }
        }
        #endif
    }

    #if compiler(>=6.4)
    @available(iOS 27.0, macOS 27.0, *)
    @ToolbarContentBuilder
    private var chatToolbar27: some ToolbarContent {
        #if canImport(UIKit)
        ToolbarItem(placement: .principal) {
            ChatTitleCapsule()
        }
        .contentMarginsRemoved()
        .sharedBackgroundVisibility(.hidden)
        .visibilityPriority(.high)
        #endif

        if scene.selectedWorkspace != nil {
            ToolbarItem(placement: .primaryAction) {
                chatFilesToolbarButton
            }
            .visibilityPriority(.automatic)
        }

        // Inspector is also reachable from the More menu, so let it collapse first in narrow columns.
        if scene.activeSessionKey != nil {
            ToolbarItem(placement: .primaryAction) {
                inspectorToolbarButton()
            }
            .visibilityPriority(.low)
        }

        if scene.selectedWorkspace != nil || scene.activeSessionKey != nil {
            ToolbarSpacer(.fixed, placement: .primaryAction)
        }

        ToolbarItem(placement: .primaryAction) {
            chatMoreActionsToolbarMenu
        }
        .visibilityPriority(.high)
    }
    #endif

    @available(iOS 26.0, macOS 26.0, *)
    @ToolbarContentBuilder
    private var chatToolbar26: some ToolbarContent {
        #if canImport(UIKit)
        ToolbarItem(placement: .principal) {
            ChatTitleCapsule()
        }
        .sharedBackgroundVisibility(.hidden)
        #endif

        ToolbarItemGroup(placement: .primaryAction) {
            if scene.selectedWorkspace != nil {
                chatFilesToolbarButton
            }
            if scene.activeSessionKey != nil {
                inspectorToolbarButton()
            }
            chatMoreActionsToolbarMenu
        }
    }

    @ToolbarContentBuilder
    private var chatToolbarLegacy: some ToolbarContent {
        #if canImport(UIKit)
        ToolbarItem(placement: .principal) {
            ChatTitleCapsule()
        }
        #endif

        ToolbarItemGroup(placement: .primaryAction) {
            if scene.selectedWorkspace != nil {
                chatFilesToolbarButton
            }
            // 检查器的一键入口：原来只能从「更多」菜单里点，菜单收起动画结束后才开始呈现，
            // 体感就是「点了没反应」。菜单里的入口保留。
            if scene.activeSessionKey != nil {
                inspectorToolbarButton()
            }
            chatMoreActionsToolbarMenu
        }
    }

    private var chatFilesToolbarButton: some View {
        Button {
            HCHaptics.light()
            scene.showWorkspaceFilesSheet = true
        } label: {
            Label("文件", systemImage: "folder")
        }
        .help("工作区文件与 Git 变更")
        .accessibilityLabel("工作区文件与 Git 变更")
        .accessibilityIdentifier("chat-files-button")
    }

    func toggleChatSearchBar() {
        HCHaptics.light()
        withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
            isSearchBarVisible.toggle()
            if isSearchBarVisible {
                isSearchFieldFocused = true
            } else {
                inChatSearchQuery = ""
                cachedSearchMatchIds = []
                activeSearchMatchMessageId = nil
                activeSearchMatchIndex = 0
                isSearchFieldFocused = false
            }
        }
    }

    private var chatMoreActionsToolbarMenu: some View {
        ChatMoreActionsMenu(
            onToggleSearch: { toggleChatSearchBar() },
            onOpenInspector: { openInspectorFromMenu() }
        )
    }

    /// Keeps the viewport adapters and `ChatScrollController` synchronized when the user
    /// toggles Accessibility Reduce Motion mid-session without remounting the scroll surface.
    static func syncReduceMotion(
        _ value: Bool,
        viewport: SwiftUIChatViewportAdapter,
        scroll: ChatScrollController,
        tableViewport: TableChatViewportAdapter? = nil,
        collectionViewport: CollectionChatViewportAdapter? = nil
    ) {
        viewport.reduceMotion = { value }
        tableViewport?.reduceMotion = { value }
        collectionViewport?.reduceMotion = { value }
        scroll.environment.reduceMotion = { value }
    }


}

/// Isolated toolbar menu leaf so `activeContextUsage`, `isCreatingSession`, and work-item store
/// updates never trigger whole-page `ChatFeatureView.body` or composer re-evaluation.
struct ChatMoreActionsMenu: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    let onToggleSearch: () -> Void
    let onOpenInspector: () -> Void
    var compactStyle: Bool = false

    var body: some View {
        Menu {
            if !store.wsConnected {
                Button {
                    Task { await store.reconnectChat() }
                } label: {
                    Label("立即重连", systemImage: "arrow.clockwise")
                }
            }
            if let wsJid = scene.selectedWorkspaceJid, let session = scene.selectedSession {
                Button {
                    HCHaptics.selection()
                    Task { await store.togglePinSession(workspaceJid: wsJid, session: session) }
                } label: {
                    Label(
                        session.isPinned ? "取消置顶当前会话" : "置顶当前会话",
                        systemImage: session.isPinned ? "pin.slash" : "pin"
                    )
                }

                if scene.selectedWorkspace?.readOnly != true, session.isImBindable {
                    Button {
                        HCHaptics.light()
                        scene.imBindingTarget = .session(
                            workspaceJid: wsJid,
                            sessionId: session.id,
                            sessionName: session.name
                        )
                    } label: {
                        let count = (session.linkedImGroups ?? []).count
                        Label {
                            Text("飞书 / IM 绑定")
                            Text(count > 0 ? "已绑定 \(count) 个群聊" : "绑定飞书等群聊")
                        } icon: {
                            Image(systemName: "paperplane")
                        }
                    }
                }
            }

            Button(action: onToggleSearch) {
                Label("搜索本会话消息", systemImage: "magnifyingglass")
            }

            Divider()

            Button(action: onOpenInspector) {
                if let pct = CompactContextRingTone.clampedPercentage(scene.activeContextUsage?.percentage) {
                    Label {
                        Text("会话详情")
                        Text("上下文已用 \(pct)%")
                    } icon: {
                        Image(systemName: "info.circle")
                    }
                } else {
                    Label("会话详情与导出", systemImage: "info.circle")
                }
            }

            if let key = scene.activeSessionKey,
               scene.selectedWorkspaceJid != nil,
               scene.selectedSessionId != nil,
               store.currentUser?.role != "guest" {
                Button {
                    HCHaptics.light()
                    Task { @MainActor in
                        await HCMenuPresentation.waitForDismissal()
                        guard scene.activeSessionKey == key, !AppLockCoordinator.shared.isLocked else { return }
                        scene.openBackgroundTasksSheet()
                    }
                } label: {
                    Label("本会话后台任务", systemImage: "square.stack.3d.up")
                }
            }

            if let ws = scene.selectedWorkspace,
               ws.workMode == "multi" || (scene.accountSession?.workItemsStore.hasKnownItems(in: ws.jid) ?? false) {
                Button {
                    HCHaptics.light()
                    scene.openPlatformDestination(.workItems)
                } label: {
                    Label("后台任务队列", systemImage: "checklist")
                }
            }

            Button(role: .destructive) {
                HCHaptics.medium()
                guard let key = scene.activeSessionKey else { return }
                Task { @MainActor in
                    await HCMenuPresentation.waitForDismissal()
                    guard scene.activeSessionKey == key, !AppLockCoordinator.shared.isLocked else { return }
                    scene.contextResetTarget = key
                }
            } label: {
                Label("清空会话上下文", systemImage: "arrow.counterclockwise")
            }

            if let ws = scene.selectedWorkspace, ws.executionMode != "container", ws.readOnly != true {
                Button {
                    HCHaptics.light()
                    Task {
                        await store.openWorkspaceDirectoryOnHost(
                            workspaceJid: ws.jid,
                            sessionId: scene.selectedSessionId
                        )
                    }
                } label: {
                    Label("在电脑上打开目录", systemImage: "arrow.up.forward.app")
                }
            }

            if let wsJid = scene.selectedWorkspaceJid {
                Divider()
                Button {
                    HCHaptics.light()
                    scene.newSessionWorkspaceJid = wsJid
                } label: {
                    Label("在此工作区新建会话", systemImage: "square.and.pencil")
                }
                .disabled(store.isCreatingSession)
            }
        } label: {
            if compactStyle {
                Image(systemName: "ellipsis")
                    .hcScaledFont(size: 16, weight: .semibold)
                    .foregroundStyle(palette.textPrimary)
                    .frame(width: 30, height: 30)
            } else {
                Image(systemName: "ellipsis.circle")
            }
        }
        .modifier(ChatMoreActionsMenuStyle(compactStyle: compactStyle))
        .help("更多会话操作")
        .accessibilityLabel("更多会话操作")
    }
}

private struct ChatMoreActionsMenuStyle: ViewModifier {
    let compactStyle: Bool

    func body(content: Content) -> some View {
        if compactStyle {
            content
                .menuIndicator(.hidden)
                .hcNativeGlassButtonStyle(prominent: false, shape: .circle)
        } else {
            content.hcQuietMenu()
        }
    }
}

#if canImport(UIKit)
/// Zero-size UIKit anchor capturing the enclosing `UIWindow` (and live window-bounds changes)
/// for multi-window keyboard geometry and Tabletop/Book posture coordination.
struct HCChatWindowAnchor: UIViewRepresentable {
    let windowBox: ChatFeatureView.WeakWindowBox

    final class AnchorView: UIView {
        var onWindowChange: (@MainActor (UIWindow?) -> Void)?
        var onWindowBoundsChange: (@MainActor (CGSize?) -> Void)?
        private var windowBoundsObservation: NSKeyValueObservation?
        private var windowLayerBoundsObservation: NSKeyValueObservation?
        private var lastReportedBoundsSize: CGSize?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            onWindowChange?(window)
            installWindowBoundsObservations(for: window)
        }

        private func installWindowBoundsObservations(for targetWindow: UIWindow?) {
            windowBoundsObservation?.invalidate()
            windowBoundsObservation = nil
            windowLayerBoundsObservation?.invalidate()
            windowLayerBoundsObservation = nil
            lastReportedBoundsSize = nil

            guard let targetWindow else {
                onWindowBoundsChange?(nil)
                return
            }
            emitWindowBounds(targetWindow.bounds.size)
            windowBoundsObservation = targetWindow.observe(\.bounds, options: [.new]) { [weak self] observed, _ in
                Task { @MainActor [weak self, weak observed] in
                    guard let self, let observed, observed === self.window else { return }
                    self.emitWindowBounds(observed.bounds.size)
                }
            }
            windowLayerBoundsObservation = targetWindow.layer.observe(\.bounds, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self, let currentWindow = self.window else { return }
                    self.emitWindowBounds(currentWindow.bounds.size)
                }
            }
        }

        private func emitWindowBounds(_ size: CGSize) {
            if let last = lastReportedBoundsSize,
               abs(last.width - size.width) < 0.5,
               abs(last.height - size.height) < 0.5 {
                return
            }
            lastReportedBoundsSize = size
            onWindowBoundsChange?(size)
        }
    }

    func makeUIView(context: Context) -> AnchorView {
        let view = AnchorView(frame: .zero)
        view.isHidden = true
        view.isUserInteractionEnabled = false
        windowBox.anchorView = view
        view.onWindowChange = { window in
            windowBox.window = window
        }
        view.onWindowBoundsChange = { size in
            windowBox.onWindowBoundsChanged?(size)
        }
        return view
    }

    func updateUIView(_ uiView: AnchorView, context: Context) {
        if windowBox.anchorView !== uiView {
            windowBox.anchorView = uiView
        }
        uiView.onWindowChange = { window in
            windowBox.window = window
        }
        uiView.onWindowBoundsChange = { size in
            windowBox.onWindowBoundsChanged?(size)
        }
        if uiView.window !== windowBox.window {
            windowBox.window = uiView.window
        }
    }
}
#endif
