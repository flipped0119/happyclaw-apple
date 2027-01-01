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

    private var sessionSelection: Binding<String?> {
        Binding(
            get: { scene.activeSessionKey },
            set: { newKey in
                guard let newKey, newKey != scene.activeSessionKey else { return }
                let parsed = SessionAddress.split(newKey)
                guard let sessionId = parsed.sessionId else { return }
                scene.openSessionFromUserAction(workspaceJid: parsed.workspaceJid, sessionId: sessionId)
            }
        )
    }

    var body: some View {
        let sections = feedModel.renderedSections
        let callbacks = rowCallbacks
        let foldCallbacks = workItemFoldCallbacks
        let triggerId = feedModel.prefetchTriggerId

        List(selection: sessionSelection) {
            if feedModel.isSearching {
                Text("仅搜索已加载的 \(feedModel.loadedRowCountInScope) 个对话")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .listRowSeparator(.hidden)
            }

            if sections.isEmpty {
                ContentUnavailableView(
                    feedModel.isSearching ? "未找到匹配的对话" : "暂无对话",
                    systemImage: "bubble.left.and.text.bubble.right"
                )
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
                .listRowBackground(Color.clear)
            } else {
                ForEach(sections) { section in
                    Section(section.title) {
                        ForEach(section.entries) { entry in
                            switch entry {
                            case .row(let rowState):
                                MacNativeSessionFeedRow(
                                    state: rowState,
                                    palette: palette,
                                    callbacks: callbacks
                                )
                                .tag(rowState.runtimeKey)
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
                }

                if !feedModel.isSearching, feedModel.loadState != .idle {
                    Section {
                        SessionFeedFooterView(
                            loadState: feedModel.loadState,
                            conversationCount: feedModel.displayedConversationCount,
                            hasUnloaded: feedModel.hasUnloadedConversations,
                            palette: palette
                        ) {
                            feedModel.retry()
                        }
                        .equatable()
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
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

/// Native macOS `.sidebar` conversation row without manual `Button` or hand-drawn selection fill,
/// letting AppKit provide Tahoe selection vibrancy, unfocused desaturation, and keyboard focus ring.
private struct MacNativeSessionFeedRow: View {
    let state: SessionRowViewState
    let palette: HappyClawPalette
    let callbacks: SessionListRowCallbacks
    @State private var isConfirmingStopTask = false

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            if state.isUnread {
                Circle()
                    .fill(palette.accent)
                    .frame(width: 6, height: 6)
                    .accessibilityLabel("未读")
            }
            if state.isAutomationRun {
                Image(systemName: "arrow.2.circlepath")
                    .hcFont(.micro, weight: .medium)
                    .foregroundStyle(.secondary)
            }
            if state.isArchived {
                Image(systemName: "archivebox")
                    .hcFont(.micro, weight: .medium)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("已归档")
            }
            if state.workItemTag != nil {
                Image(systemName: "square.stack.3d.up")
                    .hcFont(.micro, weight: .medium)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            Text(state.title)
                .hcFont(.section, weight: state.isUnread ? .semibold : .regular)
                .foregroundStyle(state.isAutomationRun ? .secondary : .primary)
                .lineLimit(1)
                .truncationMode(.tail)
            if let workItemLead = state.workItemLead {
                Text(workItemLead)
                    .hcFont(.micro, weight: .medium)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(-0.5)
            }
            if let workspaceTag = state.workspaceTag,
               HCSessionRowTagPolicy.showsInlineWorkspaceTag(isCompactDesktop: true) {
                Text(workspaceTag)
                    .hcFont(.micro, weight: .regular)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .layoutPriority(-1)
            }
            Spacer(minLength: 6)
            trailingView
        }
        .help([state.title, state.workItemLead, state.workspaceTag].compactMap { $0 }.joined(separator: " · "))
        .padding(.vertical, 2)
        .accessibilityIdentifier(state.accessibilityId)
        .modifier(SessionRowActions(state: state, callbacks: callbacks, isConfirmingStopTask: $isConfirmingStopTask))
    }

    @ViewBuilder
    private var trailingView: some View {
        if let status = state.trailingStatus {
            HStack(spacing: 4) {
                if status == .running {
                    Circle()
                        .fill(palette.accent)
                        .frame(width: 6, height: 6)
                }
                Text(status.label)
                    .hcFont(.micro, weight: .medium)
                    .foregroundStyle(palette.status(SessionStatusDot.Kind.runStatus(for: status)))
                    .lineLimit(1)
            }
        } else if let timeLabel = state.timeLabel {
            Text(timeLabel)
                .font(Font.hc(.micro, weight: .regular).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }
}
#endif
