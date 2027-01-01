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

    /// Holds the 6 reference-type chat coordinators behind a single `private` `@State` box so
    /// SwiftUI's `@State` macro defers allocation lazily instead of heap-allocating 6 instances on
    /// every parent re-initialization of `ChatFeatureView`.
    @MainActor
    private final class Coordinators {
        let scroll = ChatScrollController()
        let viewport = SwiftUIChatViewportAdapter()
        let tableViewport = TableChatViewportAdapter()
        let rowUIState = ChatRowUIStateStore()
        let rowPin = ChatRowPin()
        let collectionViewport = CollectionChatViewportAdapter()
        let compactFloating = HCCompactFloatingController()
        #if canImport(UIKit)
        let windowBox = WeakWindowBox()
        #endif
    }

    #if canImport(UIKit)
    /// Non-reactive reference box capturing the local scene `UIWindow` so multi-window keyboard
    /// geometry conversion never falls back to global key-window lookups or triggers SwiftUI redraws.
    @MainActor
    final class WeakWindowBox {
        weak var window: UIWindow?
    }
    #endif

    @State private var coordinators = Coordinators()
    /// Owns every programmatic movement of the list; the view only forwards events to it.
    var scroll: ChatScrollController { coordinators.scroll }
    var viewport: SwiftUIChatViewportAdapter { coordinators.viewport }
    /// The Mac table engine's adapter (`HCChatListEnginePolicy`); idle on other platforms.
    var tableViewport: TableChatViewportAdapter { coordinators.tableViewport }
    var rowUIState: ChatRowUIStateStore { coordinators.rowUIState }
    var rowPin: ChatRowPin { coordinators.rowPin }
    /// Adapter of the `UICollectionView` list engine (`HCChatListEnginePolicy`).
    var collectionViewport: CollectionChatViewportAdapter { coordinators.collectionViewport }
    var compactFloating: HCCompactFloatingController { coordinators.compactFloating }

    @State var isContentUnderTopBar = false
    /// Top safe-area clearance captured outside `ChatCollectionList`'s `.ignoresSafeArea(.container, edges: .top)`
    /// so SwiftUI `.safeAreaBar(edge: .top)` insets never collapse to 0 inside `UICollectionView`.
    @State var collectionTopSafeAreaInset: CGFloat = 0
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
    @State var rowAction: ChatRowAction?
    @State var freshRows = ChatFreshRows()
    @FocusState var isSearchFieldFocused: Bool

    init() {}

    /// Coordinate space of the scroll content, shared by the row extents and the visible band.
    nonisolated static let contentSpace = "chat-scroll-content"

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
        let loading = scene.activeSessionKey.map { store.loadingMessageKeys.contains($0) } ?? false
        return HCReadingColumnPolicy.centersComposer(
            isMac: HCReadingColumnPolicy.isMacPlatform,
            hasMessages: !scene.activeMessages.isEmpty,
            isLoading: loading,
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
        // A long reply is several rows on iOS: aim at the one with the hit, not the reply's head.
        let query = inChatSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let message = scene.activeMessages.first { $0.id == messageId }
        let hitPart = message.map { ChatCollectionLayoutInput.searchHitPart(in: $0, query: query) } ?? 0
        // A hit in a long code block: open the block, so the line with the hit is shown (on iOS
        // a collapsed chunked block leaves out the chunk row that holds it).
        if let message, let key = ChatCollectionCodeFold.foldKey(
            forSearch: query, messageId: message.id, content: ChatCollectionLayoutInput.displayContent(for: message),
            rowsSplit: surfaceEngine == .collectionView && ChatCollectionLayoutInput.splitsIntoParts(message)
        ) {
            let rowScope = ChatRowKeys.key(of: message.id, in: scene.activeMessages)
            rowUIState.setCode(ChatRowUIStateStore.key(scope: rowScope, part: key), true)
        }
        collectionViewport.focusPart(hitPart, ofMessage: messageId)
        updateRenderWindow({ $0.include(messageId, in: scene.activeMessages, sessionKey: scene.activeSessionKey) }) {
            scroll.perform(.searchJump(messageId: messageId))
        }
    }


    var body: some View {
        @Bindable var bindableScene = scene
        let baseContent = chatContentVStack
            .navigationTitle(scene.selectedSession?.name ?? "HappyClaw")
        #if canImport(UIKit)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(horizontalSizeClass == .compact ? .hidden : .automatic, for: .tabBar)
            .toolbar(isCompactFloatingEligible ? .hidden : .automatic, for: .navigationBar)
            .background { HCChatWindowAnchor(windowBox: coordinators.windowBox) }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
                isSoftwareKeyboardCoveringComposer = HCKeyboardFramePolicy.coversComposer(note, in: coordinators.windowBox.window)
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
                isSoftwareKeyboardCoveringComposer = false
            }
        #else
            // macOS: the window draws the title itself (session name, then workspace and
            // connection state); clicking it opens the same actions as iOS's title button.
            .navigationSubtitle(HCMacWindowTitlePolicy.subtitle(
                workspaceName: scene.selectedWorkspace?.name,
                connected: store.wsConnected
            ))
            .toolbarTitleMenu { macTitleMenu }
        #endif

        // Mac: plain toolbar glyphs like Mail and NetNewsWire, not one large glass capsule.
        applyingChatShellSheetsIfNeeded(
            to: applyingChatToolbar(to: baseContent)
                .task { await store.loadChatSkillsIfNeeded() }
        )
    }

    @ViewBuilder
    private func applyingChatShellSheetsIfNeeded<V: View>(to view: V) -> some View {
        // When hosted inside `UnifiedRegularSplitShell`, these scene-driven sheets (notably
        // `WorkspaceFilesBrowserSheet` with unsaved file drafts) are presented above the
        // Book Posture branch so hinge transitions never dismiss active editor sessions.
        if shellTransientState != nil {
            view
        } else {
            @Bindable var bindableScene = scene
            view
                #if canImport(UIKit) && canImport(SafariServices)
                .sheet(item: $bindableScene.presentedWebPage) { page in
                    HCSafariView(url: page.url).ignoresSafeArea(edges: .bottom)
                }
                #endif
                .sheet(item: Binding<WorkspaceGroup?>(
                    get: { scene.showWorkspaceFilesSheet ? scene.selectedWorkspace : nil },
                    set: {
                        if $0 == nil {
                            scene.showWorkspaceFilesSheet = false
                            scene.pendingFilesBrowserSubpath = ""
                        }
                    }
                )) { ws in
                    WorkspaceFilesBrowserSheet(
                        workspace: ws,
                        sessionId: scene.selectedSessionId,
                        initialSubpath: scene.pendingFilesBrowserSubpath
                    )
                }
                .sheet(item: $bindableScene.backgroundTasksSheet) { request in
                    BackgroundTasksSheetView(request: request)
                        .presentationDetents([.medium, .large])
                        .presentationDragIndicator(.visible)
                        .hcAdaptiveSheetFrame(minWidth: 520, idealWidth: 620, minHeight: 460, idealHeight: 640)
                }
                .sheet(isPresented: $bindableScene.showQuickSwitcher, onDismiss: {
                    if let jid = store.deferredSessionCreationWorkspaceJid {
                        store.deferredSessionCreationWorkspaceJid = nil
                        scene.newSessionWorkspaceJid = jid
                    }
                }) {
                    QuickWorkspaceSwitcherSheet()
                        .presentationDetents([.medium, .large])
                        .presentationDragIndicator(.visible)
                        .hcAdaptiveSheetFrame(minWidth: 460, idealWidth: 520, minHeight: 440, idealHeight: 560)
                }
        }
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
                .foregroundStyle(palette.textPrimary)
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
                    .foregroundStyle(palette.textPrimary)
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
/// Zero-size UIKit anchor capturing the enclosing `UIWindow` for multi-window keyboard geometry.
private struct HCChatWindowAnchor: UIViewRepresentable {
    let windowBox: ChatFeatureView.WeakWindowBox

    final class AnchorView: UIView {
        var onWindowChange: (@MainActor (UIWindow?) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            onWindowChange?(window)
        }
    }

    func makeUIView(context: Context) -> AnchorView {
        let view = AnchorView(frame: .zero)
        view.isHidden = true
        view.isUserInteractionEnabled = false
        view.onWindowChange = { window in
            windowBox.window = window
        }
        return view
    }

    func updateUIView(_ uiView: AnchorView, context: Context) {
        uiView.onWindowChange = { window in
            windowBox.window = window
        }
        if uiView.window !== windowBox.window {
            windowBox.window = uiView.window
        }
    }
}
#endif
