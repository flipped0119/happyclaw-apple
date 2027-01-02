import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

enum HCWorkspaceScopeManagerPresentation: Equatable, Sendable {
    /// Pushes into the sidebar column's `NavigationStack` so workspace search/reorder/archive
    /// stays flush inside the 300pt floating glass drawer with zero protruding popover chrome.
    case navigationPush
    /// Presents as a native sheet when no sidebar `NavigationStack` wraps the trigger
    /// (compact iPhone toolbar principal item or macOS standalone `NavigationSplitView`).
    case sheet
}

enum HCWorkspaceScopeTriggerInteraction: Equatable, Sendable {
    /// Direct tap pushes the single-layer translucent workspace page inside the drawer's
    /// `NavigationStack`, eliminating double-stacked floating `Menu` glass over the drawer (FLP-544).
    case directNavigationPush
    /// Native downward `Menu` for compact top bar / macOS standalone sidebar where no floating
    /// Liquid Glass drawer sits underneath.
    case menu
}

enum HCWorkspaceScopeSwitcherSurfacePolicy: Equatable, Sendable {
    case embeddedGlassSidebar
    case standaloneSheet

    static func resolve(embeddedInNavigationStack: Bool) -> Self {
        embeddedInNavigationStack ? .embeddedGlassSidebar : .standaloneSheet
    }

    /// Embedded in-drawer workspace page uses `.plain` + `.scrollContentBackground(.hidden)` so
    /// iOS 27 `.reorderable()` sections never acquire opaque/tinted grouped platters or double
    /// horizontal insets over the single-layer Liquid Glass drawer (FLP-544).
    var usesPlainTranslucentListStyle: Bool { self == .embeddedGlassSidebar }
    var usesTransparentNavigationContainer: Bool { self == .embeddedGlassSidebar }
    var usesOpaqueGroupedCardRowBackground: Bool { self == .standaloneSheet }
    var hidesRowSeparators: Bool { self == .embeddedGlassSidebar }
    /// Keep the system navigation bar hidden identically to the root sidebar column so pushing or
    /// popping inside the floating drawer never triggers a navigation-bar show/hide jump (FLP-561).
    var hidesNavigationBar: Bool { self == .embeddedGlassSidebar }
    var navigationBarVisibility: Visibility { hidesNavigationBar ? .hidden : .visible }
    var usesInlineHeaderAndSearchBar: Bool { self == .embeddedGlassSidebar }
    var usesNativeNavigationBarSearchable: Bool { self == .standaloneSheet }
    var preservesInteractivePopGesture: Bool { self == .embeddedGlassSidebar }
    var newWorkspaceSymbolName: String { self == .embeddedGlassSidebar ? "plus" : "folder.badge.plus" }
    var navigationTitle: String {
        switch self {
        case .embeddedGlassSidebar: return "工作区"
        case .standaloneSheet: return "切换工作区"
        }
    }
}

/// Nonisolated presentation & menu-item rules for `WorkspaceScopeTrigger` (FLP-533 / FLP-544).
enum HCWorkspaceScopeMenuPolicy {
    static func managerPresentation(
        isSidebarColumn: Bool,
        supportsSidebarNavigationPush: Bool
    ) -> HCWorkspaceScopeManagerPresentation {
        (isSidebarColumn && supportsSidebarNavigationPush) ? .navigationPush : .sheet
    }

    static func triggerInteraction(
        isSidebarColumn: Bool,
        supportsSidebarNavigationPush: Bool
    ) -> HCWorkspaceScopeTriggerInteraction {
        managerPresentation(
            isSidebarColumn: isSidebarColumn,
            supportsSidebarNavigationPush: supportsSidebarNavigationPush
        ) == .navigationPush ? .directNavigationPush : .menu
    }

    static func triggerDisclosureSymbolName(
        interaction: HCWorkspaceScopeTriggerInteraction
    ) -> String {
        switch interaction {
        case .directNavigationPush: return "chevron.right"
        case .menu: return "chevron.down"
        }
    }

    static func dispatchesImmediately(
        action: WorkspaceScopeAction,
        presentation: HCWorkspaceScopeManagerPresentation
    ) -> Bool {
        guard presentation == .navigationPush else { return false }
        switch action {
        case .select, .toolbar(.layoutToggle):
            return true
        case .icon, .session, .toolbar:
            return false
        }
    }

    static func visibleActiveWorkspaces(
        orderedWorkspaces: [WorkspaceGroup],
        candidates: [String: HCWorkspaceAttentionCandidate],
        selectedWorkspaceJid: String?
    ) -> [WorkspaceGroup] {
        orderedWorkspaces.filter { workspace in
            if workspace.jid == selectedWorkspaceJid { return true }
            return candidates[workspace.jid]?.isArchived != true
        }
    }

    static func menuSubtitle(count: Int, signal: HCWorkspaceAttentionSignal?) -> String {
        let base = "\(count) 个对话"
        guard let signal else { return base }
        return "\(base) · \(signal.label)"
    }

    static func menuSymbolName(
        workspace: WorkspaceGroup,
        selected: Bool,
        signal: HCWorkspaceAttentionSignal?
    ) -> String {
        if selected { return "checkmark" }
        switch signal {
        case .waiting: return "exclamationmark.circle"
        case .unread: return "smallcircle.filled.circle"
        case .running: return "bolt.circle"
        case nil:
            if workspace.isHome == true || workspace.isMyHome == true {
                return "sparkles"
            }
            return HCWorkspaceAutoIconKind.classify(workspace).symbolName
        }
    }
}

enum WorkspaceScopeAction {
    case select(SessionFeed.Scope)
    case icon(WorkspaceGroup)
    case session(String)
    case toolbar(HCConversationListToolbarLayout.Action)
}

struct WorkspaceScopeTrigger<TriggerLabel: View>: View {
    let store: AppStore
    let scene: SceneSession
    let feed: SessionFeedModel
    let scope: SessionFeed.Scope?
    let sidebar: Bool
    var supportsSidebarNavigationPush: Bool = false
    let extraActions: [HCConversationListToolbarLayout.Action]
    let onOpenManager: () -> Void
    let perform: (WorkspaceScopeAction) -> Void
    @ViewBuilder let label: (Bool) -> TriggerLabel

    private var selectedJid: String? {
        if case let .workspace(jid) = scope { return jid }
        return nil
    }

    private func hasAttention(candidates: Dictionary<String, HCWorkspaceAttentionCandidate>.Values) -> Bool {
        guard let scope, case .workspace = scope else { return false }
        return HCWorkspaceAttentionProjection.hasOtherWorkspaceAttention(
            scope: scope, candidates: candidates
        )
    }

    var body: some View {
        let projection = WorkspaceSidebarProjection(
            store: store, account: scene.accountSession, mode: .all, query: "", manualOpen: false
        )
        let attention = hasAttention(candidates: projection.candidates.values)
        let title = scope == nil ? "工作区" : feed.scopeTitle
        let interaction = HCWorkspaceScopeMenuPolicy.triggerInteraction(
            isSidebarColumn: sidebar,
            supportsSidebarNavigationPush: supportsSidebarNavigationPush
        )
        let accessibilitySummary = "切换工作区，当前\(title)\(attention ? "，其他工作区有待处理、未读或运行中的会话" : "")"

        switch interaction {
        case .directNavigationPush:
            Button {
                HCHaptics.selection()
                onOpenManager()
            } label: {
                label(attention)
            }
            .accessibilityLabel(accessibilitySummary)
            .accessibilityHint("在侧栏内打开全部工作区列表")
            .accessibilityIdentifier("chat-list-scope-menu")

        case .menu:
            let savedCustomOrder = HCSessionSwitchHistoryStore.savedCustomWorkspaceOrder(
                for: store, account: scene.accountSession
            )
            let orderedWorkspaces = projection.orderedWorkspaces(customOrder: savedCustomOrder)
            let activeWorkspaces = HCWorkspaceScopeMenuPolicy.visibleActiveWorkspaces(
                orderedWorkspaces: orderedWorkspaces,
                candidates: projection.candidates,
                selectedWorkspaceJid: selectedJid
            )
            let totalCount = projection.candidates.keys.reduce(0) { $0 + feed.conversationCount(in: $1) }
            let directory = (scope == nil)

            Menu {
                Section {
                    Button {
                        HCHaptics.selection()
                        perform(.select(.all))
                    } label: {
                        Text("全部工作区")
                        Text("\(totalCount) 个对话")
                        Image(systemName: scope == .all ? "checkmark" : "tray.full")
                    }
                    .accessibilityIdentifier("chat-list-scope-all")
                }

                if !activeWorkspaces.isEmpty {
                    Section("工作区") {
                        ForEach(activeWorkspaces) { ws in
                            let selected = selectedJid == ws.jid
                            let signal = projection.candidates[ws.jid]?.primarySignal
                            let count = feed.conversationCount(in: ws.jid)
                            Button {
                                HCHaptics.selection()
                                HCSessionSwitchHistoryStore.shared.recordHumanInteraction(
                                    for: store,
                                    account: scene.accountSession,
                                    workspaceJid: ws.jid,
                                    sessionId: nil,
                                    at: store.now()
                                )
                                perform(.select(.workspace(ws.jid)))
                            } label: {
                                Text(ws.name)
                                Text(HCWorkspaceScopeMenuPolicy.menuSubtitle(count: count, signal: signal))
                                Image(
                                    systemName: HCWorkspaceScopeMenuPolicy.menuSymbolName(
                                        workspace: ws,
                                        selected: selected,
                                        signal: signal
                                    )
                                )
                            }
                            .accessibilityIdentifier("chat-list-scope-\(ws.jid)")
                        }
                    }
                }

                Section {
                    if !sidebar {
                        Button {
                            HCHaptics.selection()
                            perform(.toolbar(.layoutToggle))
                        } label: {
                            Label(
                                directory ? "平铺显示对话" : "按工作区分组",
                                systemImage: directory ? "list.bullet" : "list.bullet.indent"
                            )
                        }
                        .accessibilityIdentifier("chat-list-scope-layout-toggle")
                    }

                    if extraActions.contains(.inbox) {
                        Button {
                            HCHaptics.selection()
                            perform(.toolbar(.inbox))
                        } label: {
                            Label("收件箱", systemImage: "tray")
                        }
                    }
                    if extraActions.contains(.commandPalette) {
                        Button {
                            HCHaptics.selection()
                            perform(.toolbar(.commandPalette))
                        } label: {
                            Label("命令面板", systemImage: "command")
                        }
                    }
                    if extraActions.contains(.workspaceFiles) {
                        Button {
                            HCHaptics.selection()
                            perform(.toolbar(.workspaceFiles))
                        } label: {
                            Label("浏览工作区文件", systemImage: "folder")
                        }
                    }
                    Button {
                        HCHaptics.selection()
                        perform(.toolbar(.newWorkspace))
                    } label: {
                        Label("新建工作区…", systemImage: "folder.badge.plus")
                    }
                    .accessibilityIdentifier("chat-list-scope-new-workspace")

                    Button {
                        HCHaptics.selection()
                        onOpenManager()
                    } label: {
                        Label("管理与排序工作区…", systemImage: "slider.horizontal.3")
                    }
                    .accessibilityIdentifier("chat-list-scope-manage")
                }
            } label: {
                label(attention)
            }
            .menuIndicator(.hidden)
            .menuOrder(.fixed)
            .accessibilityLabel(accessibilitySummary)
            .accessibilityIdentifier("chat-list-scope-menu")
        }
    }
}

/// Hosts the full search / drag-to-reorder / archive workspace manager either pushed inside the
/// sidebar column's `NavigationStack` (100% flush inside the 300pt floating glass drawer) or as a
/// clean native sheet when no sidebar navigation stack wraps the trigger.
struct WorkspaceScopeManagerModifier: ViewModifier {
    @Binding var isPresented: Bool
    let presentation: HCWorkspaceScopeManagerPresentation
    let store: AppStore
    let scene: SceneSession
    let feed: SessionFeedModel
    let scope: SessionFeed.Scope?
    let extraActions: [HCConversationListToolbarLayout.Action]
    let perform: (WorkspaceScopeAction) -> Void
    @State private var pending: WorkspaceScopeAction?

    func body(content: Content) -> some View {
        switch presentation {
        case .navigationPush:
            content.navigationDestination(isPresented: $isPresented) {
                managerView(embeddedInNavigationStack: true)
            }
        case .sheet:
            content.background {
                Color.clear
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .sheet(isPresented: $isPresented) {
                        managerView(embeddedInNavigationStack: false)
                            #if canImport(UIKit)
                            .hcMediumOrLargeSheetDetents()
                            .presentationDragIndicator(.visible)
                            #else
                            .hcAdaptiveSheetFrame(minWidth: 360, idealWidth: 400, minHeight: 460, idealHeight: 560)
                            #endif
                    }
            }
        }
    }

    @ViewBuilder
    private func managerView(embeddedInNavigationStack: Bool) -> some View {
        WorkspaceScopeSwitcherView(
            store: store,
            account: scene.accountSession,
            feed: feed,
            scope: scope,
            extraActions: extraActions,
            sidebar: WorkspaceSidebarProjection(
                store: store, account: scene.accountSession, mode: .all, query: "", manualOpen: false
            ),
            embeddedInNavigationStack: embeddedInNavigationStack
        ) { action in
            HCHaptics.selection()
            if HCWorkspaceScopeMenuPolicy.dispatchesImmediately(action: action, presentation: presentation) {
                pending = nil
                perform(action)
                isPresented = false
            } else {
                pending = action
                isPresented = false
            }
        }
        .onAppear {
            pending = nil
        }
        .onDisappear {
            guard !isPresented, let action = pending else { return }
            pending = nil
            perform(action)
        }
    }
}
