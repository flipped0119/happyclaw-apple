#if canImport(AppKit)
import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Shared incremental minimal session feed for the macOS sidebar (#121 L3), consuming the exact
/// same `SessionFeedModel`, `SessionListRowView`, `AutomationGroupRowView`, and footer as iOS.
struct MacMinimalSessionFeedView: View {
    let scene: SceneSession
    private var store: AppStore { scene.store }
    @Environment(\.hcPalette) private var palette
    @Binding var searchText: String
    @Binding var activeScope: SessionFeed.Scope
    let onRenameSession: (String, SessionInfo) -> Void
    let onDeleteSession: (String, SessionInfo) -> Void

    @State private var feedModel: SessionFeedModel

    init(
        scene: SceneSession,
        searchText: Binding<String>,
        activeScope: Binding<SessionFeed.Scope>,
        onRenameSession: @escaping (String, SessionInfo) -> Void,
        onDeleteSession: @escaping (String, SessionInfo) -> Void
    ) {
        self.scene = scene
        self._searchText = searchText
        self._activeScope = activeScope
        self.onRenameSession = onRenameSession
        self.onDeleteSession = onDeleteSession
        self._feedModel = State(initialValue: SessionFeedModel(store: scene.store, sceneSession: scene, promotePinned: false))
    }

    private var rowCallbacks: SessionListRowCallbacks {
        SessionListRowCallbacks(
            onOpen: { row in
                scene.openSessionFromUserAction(workspaceJid: row.workspaceJid, sessionId: row.sessionId)
            },
            onTogglePin: { row in
                guard let full = feedModel.session(for: row.id) else { return }
                Task { await store.togglePinSession(workspaceJid: full.workspaceJid, session: full.session) }
            },
            onRename: { row in
                guard let full = feedModel.session(for: row.id) else { return }
                onRenameSession(full.workspaceJid, full.session)
            },
            onToggleUnread: { row in
                feedModel.toggleUnread(workspaceJid: row.workspaceJid, sessionId: row.sessionId)
            },
            onOpenWorkspace: { row in
                feedModel.setScope(.workspace(row.workspaceJid))
                activeScope = feedModel.scope
            },
            onInterrupt: { row in
                Task { _ = await store.interruptSession(workspaceJid: row.workspaceJid, sessionId: row.sessionId) }
            },
            onDelete: { row in
                guard let full = feedModel.session(for: row.id) else { return }
                onDeleteSession(full.workspaceJid, full.session)
            },
            onBindIm: { row in
                scene.imBindingTarget = .session(
                    workspaceJid: row.workspaceJid,
                    sessionId: row.sessionId,
                    sessionName: row.title
                )
            },
            onStopWorkItem: { itemId in
                Task { [account = scene.accountSession] in await account?.stopWorkItemFromList(id: itemId) }
            },
            onOpenWorkItemQueue: { scene.openPlatformDestination(.workItems) }
        )
    }

    private var workItemFoldCallbacks: WorkItemFoldCallbacks {
        WorkItemFoldCallbacks(
            onToggleFold: { feedModel.toggleWorkItemFold($0) },
            onToggleEnded: { feedModel.toggleWorkItemEndedFold($0) },
            onOpenChild: { scene.openSessionFromUserAction(workspaceJid: $0.workspaceJid, sessionId: $0.sessionId) },
            onStopChild: { child in
                Task { [account = scene.accountSession] in await account?.stopWorkItemFromList(id: child.itemId) }
            },
            onOpenQueue: { scene.openPlatformDestination(.workItems) }
        )
    }

    var body: some View {
        let sections = feedModel.renderedSections
        let callbacks = rowCallbacks
        let foldCallbacks = workItemFoldCallbacks
        let triggerId = feedModel.prefetchTriggerId

        VStack(spacing: 0) {
            if feedModel.isSearching {
                HStack(spacing: 6) {
                    Text("仅搜索已加载的 \(feedModel.loadedRowCountInScope) 个对话")
                        .font(.caption2)
                        .foregroundStyle(palette.textMuted)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if sections.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "bubble.left.and.text.bubble.right")
                                .font(.title2)
                                .foregroundStyle(palette.textMuted)
                            Text(feedModel.isSearching ? "未找到匹配的对话" : "暂无对话")
                                .font(.caption)
                                .foregroundStyle(palette.textSecondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 44)
                    } else {
                        ForEach(sections) { section in
                            Text(section.title)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(palette.textMuted)
                                .padding(.horizontal, 10)
                                .padding(.top, 8)
                                .padding(.bottom, 2)

                            ForEach(section.entries) { entry in
                                switch entry {
                                case .row(let rowState):
                                    SessionListRowView(
                                        state: rowState,
                                        palette: palette,
                                        isCompactDesktop: true,
                                        callbacks: callbacks
                                    )
                                    .equatable()
                                    .onAppear {
                                        if rowState.id == triggerId {
                                            feedModel.handleRowAppear(rowState.id)
                                        }
                                    }
                                case .workItem(let line):
                                    WorkItemFoldEntryView(
                                        state: line,
                                        palette: palette,
                                        isCompactDesktop: true,
                                        callbacks: foldCallbacks
                                    )
                                    .equatable()
                                case .automationGroup(let groupState):
                                    AutomationGroupRowView(
                                        state: groupState,
                                        palette: palette,
                                        isCompactDesktop: true
                                    ) {
                                        feedModel.toggleGroup(groupState.id)
                                    }
                                    .equatable()
                                }
                            }
                        }

                        if !feedModel.isSearching, feedModel.loadState != .idle {
                            SessionFeedFooterView(
                                loadState: feedModel.loadState,
                                conversationCount: feedModel.displayedConversationCount,
                                hasUnloaded: feedModel.hasUnloadedConversations,
                                palette: palette
                            ) {
                                feedModel.retry()
                            }
                            .equatable()
                            .padding(.top, 6)
                        }
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
            }
        }
        .onAppear {
            feedModel.query = searchText
            feedModel.start()
            feedModel.startObserving()
            activeScope = feedModel.scope
        }
        .onDisappear {
            feedModel.stopObserving()
        }
        .onChange(of: activeScope) { _, newScope in
            if feedModel.scope != newScope { feedModel.setScope(newScope) }
        }
        .onChange(of: searchText) { _, newValue in
            if feedModel.query != newValue {
                feedModel.query = newValue
            }
        }
    }
}
#endif
