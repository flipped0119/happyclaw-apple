import SwiftUI
import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

enum HCDirectoryActionID: String, Equatable, Sendable {
    case workspaceSettings
    case setWorkspaceIcon
    case toggleArchiveWorkspace
    case togglePinWorkspace
    case newSession
    case browseFiles
    case openHostDirectory
    case toggleWorkMode
    case renameWorkspace
    case bindProfile
    case bindWorkspaceIm
    case deleteWorkspace
    case interruptSession
    case togglePinSession
    case renameSession
    case bindSessionIm
    case deleteSession

    var isWorkspaceAction: Bool {
        switch self {
        case .workspaceSettings, .setWorkspaceIcon, .toggleArchiveWorkspace, .togglePinWorkspace, .newSession, .browseFiles,
             .openHostDirectory, .toggleWorkMode, .renameWorkspace, .bindProfile,
             .bindWorkspaceIm, .deleteWorkspace:
            return true
        case .interruptSession, .togglePinSession, .renameSession, .bindSessionIm, .deleteSession:
            return false
        }
    }

    var isSessionAction: Bool { !isWorkspaceAction }
}

enum HCDirectoryActionTint: Equatable, Sendable {
    case none
    case accent
    case orange
    case red
}

struct HCDirectoryRowActionItem: Identifiable, Equatable, Sendable {
    let id: HCDirectoryActionID
    let title: String
    let systemImage: String
    var isDestructive: Bool = false
    var isDisabled: Bool = false
    var tint: HCDirectoryActionTint = .none
    var followsDivider: Bool = false
    var precedesDivider: Bool = false
}

struct HCDirectoryActionCapabilities: Equatable, Sendable {
    var newSessionSymbol: String = "square.and.pencil"
    var hasWorkspaceSettings: Bool = false
    var hasSetWorkspaceIcon: Bool = false
    var canArchiveWorkspace: Bool = false
    var isWorkspaceArchived: Bool = false
    var hasOpenHostDirectory: Bool = false
    var hasToggleWorkMode: Bool = false
    var hasBindWorkspaceIm: Bool = false
    var hasRenameSession: Bool = false
    var hasBindSessionIm: Bool = false
    var isSessionRunning: Bool = false
    var isSessionStopping: Bool = false
}

struct HCDirectoryResolvedRowActions: Equatable, Sendable {
    let leadingSwipe: [HCDirectoryRowActionItem]
    let trailingSwipe: [HCDirectoryRowActionItem]
    let contextMenu: [HCDirectoryRowActionItem]

    static let empty = HCDirectoryResolvedRowActions(leadingSwipe: [], trailingSwipe: [], contextMenu: [])

    var isEmpty: Bool {
        leadingSwipe.isEmpty && trailingSwipe.isEmpty && contextMenu.isEmpty
    }
}

enum HCWorkspaceDirectorySwipeScope: Equatable, Sendable {
    case workspace(workspace: WorkspaceGroup, canDeleteAndPin: Bool)
    case session(workspace: WorkspaceGroup, session: SessionInfo)
    case disabled

    func resolvedActions(capabilities: HCDirectoryActionCapabilities) -> HCDirectoryResolvedRowActions {
        switch self {
        case let .workspace(workspace, canDeleteAndPin):
            var leading: [HCDirectoryRowActionItem] = []
            if canDeleteAndPin {
                leading.append(
                    HCDirectoryRowActionItem(
                        id: .togglePinWorkspace,
                        title: workspace.isPinned ? "取消置顶" : "置顶",
                        systemImage: workspace.isPinned ? "pin.slash.fill" : "pin.fill",
                        tint: .orange
                    )
                )
            }

            var trailing: [HCDirectoryRowActionItem] = []
            if canDeleteAndPin {
                trailing.append(
                    HCDirectoryRowActionItem(
                        id: .deleteWorkspace,
                        title: "删除",
                        systemImage: "trash",
                        isDestructive: true
                    )
                )
            }
            trailing.append(
                HCDirectoryRowActionItem(
                    id: .renameWorkspace,
                    title: "重命名",
                    systemImage: "pencil",
                    tint: .orange
                )
            )
            trailing.append(
                HCDirectoryRowActionItem(
                    id: .newSession,
                    title: "新会话",
                    systemImage: capabilities.newSessionSymbol,
                    tint: .accent
                )
            )

            var menu: [HCDirectoryRowActionItem] = []
            if capabilities.hasWorkspaceSettings {
                menu.append(HCDirectoryRowActionItem(id: .workspaceSettings, title: "工作区设置", systemImage: "gearshape"))
            }
            if capabilities.hasSetWorkspaceIcon && workspace.readOnly != true {
                menu.append(HCDirectoryRowActionItem(id: .setWorkspaceIcon, title: "设置图标", systemImage: "face.smiling"))
            }
            if capabilities.canArchiveWorkspace && HCWorkspaceArchivePartition.canArchive(workspace) {
                menu.append(HCDirectoryRowActionItem(
                    id: .toggleArchiveWorkspace,
                    title: capabilities.isWorkspaceArchived ? "取消归档" : "归档工作区",
                    systemImage: capabilities.isWorkspaceArchived ? "tray.and.arrow.up" : "archivebox"
                ))
            }
            if canDeleteAndPin {
                menu.append(
                    HCDirectoryRowActionItem(
                        id: .togglePinWorkspace,
                        title: workspace.isPinned ? "取消置顶工作区" : "置顶工作区",
                        systemImage: workspace.isPinned ? "pin.slash" : "pin"
                    )
                )
            }
            menu.append(HCDirectoryRowActionItem(id: .newSession, title: "新建会话", systemImage: capabilities.newSessionSymbol))
            menu.append(HCDirectoryRowActionItem(id: .browseFiles, title: "浏览工作区文件与目录", systemImage: "folder"))
            if workspace.readOnly != true {
                if workspace.executionMode != "container", capabilities.hasOpenHostDirectory {
                    menu.append(HCDirectoryRowActionItem(id: .openHostDirectory, title: "在宿主机打开目录", systemImage: "arrow.up.forward.app"))
                }
                if capabilities.hasToggleWorkMode {
                    menu.append(
                        HCDirectoryRowActionItem(
                            id: .toggleWorkMode,
                            title: workspace.workMode == "multi" ? "切换为单任务模式" : "切换为多任务模式",
                            systemImage: workspace.workMode == "multi" ? "square" : "square.stack.3d.up"
                        )
                    )
                }
            }
            menu.append(HCDirectoryRowActionItem(id: .renameWorkspace, title: "重命名工作区", systemImage: "pencil"))
            if workspace.readOnly != true {
                menu.append(HCDirectoryRowActionItem(id: .bindProfile, title: "绑定智能体档案", systemImage: "person.crop.square"))
                if capabilities.hasBindWorkspaceIm {
                    menu.append(HCDirectoryRowActionItem(id: .bindWorkspaceIm, title: "绑定飞书 / IM 话题群", systemImage: "paperplane"))
                }
            }
            if canDeleteAndPin {
                menu.append(
                    HCDirectoryRowActionItem(
                        id: .deleteWorkspace,
                        title: "删除工作区",
                        systemImage: "trash",
                        isDestructive: true,
                        followsDivider: true
                    )
                )
            }
            return HCDirectoryResolvedRowActions(leadingSwipe: leading, trailingSwipe: trailing, contextMenu: menu)

        case let .session(workspace, session):
            let active = capabilities.isSessionRunning || capabilities.isSessionStopping
            let leading = [
                HCDirectoryRowActionItem(
                    id: .togglePinSession,
                    title: session.isPinned ? "取消置顶" : "置顶",
                    systemImage: session.isPinned ? "pin.slash.fill" : "pin.fill",
                    tint: .orange
                )
            ]

            var trailing: [HCDirectoryRowActionItem] = []
            if active {
                trailing.append(
                    HCDirectoryRowActionItem(
                        id: .interruptSession,
                        title: capabilities.isSessionStopping ? "停止中" : "中断",
                        systemImage: "stop.circle.fill",
                        isDisabled: capabilities.isSessionStopping,
                        tint: .red
                    )
                )
            }
            trailing.append(HCDirectoryRowActionItem(id: .deleteSession, title: "删除", systemImage: "trash", isDestructive: true))
            if capabilities.hasRenameSession {
                trailing.append(HCDirectoryRowActionItem(id: .renameSession, title: "重命名", systemImage: "pencil", tint: .accent))
            }

            var menu: [HCDirectoryRowActionItem] = []
            if active {
                menu.append(
                    HCDirectoryRowActionItem(
                        id: .interruptSession,
                        title: capabilities.isSessionStopping ? "正在停止…" : "中断当前生成",
                        systemImage: "stop.circle",
                        isDisabled: capabilities.isSessionStopping,
                        precedesDivider: true
                    )
                )
            }
            menu.append(
                HCDirectoryRowActionItem(
                    id: .togglePinSession,
                    title: session.isPinned ? "取消置顶会话" : "置顶会话",
                    systemImage: session.isPinned ? "pin.slash" : "pin"
                )
            )
            if capabilities.hasRenameSession {
                menu.append(HCDirectoryRowActionItem(id: .renameSession, title: "重命名会话", systemImage: "pencil"))
            }
            if workspace.readOnly != true, session.isImBindable, capabilities.hasBindSessionIm {
                menu.append(HCDirectoryRowActionItem(id: .bindSessionIm, title: "飞书 / IM 绑定", systemImage: "paperplane"))
            }
            menu.append(HCDirectoryRowActionItem(id: .deleteSession, title: "删除会话", systemImage: "trash", isDestructive: true))
            return HCDirectoryResolvedRowActions(leadingSwipe: leading, trailingSwipe: trailing, contextMenu: menu)

        case .disabled:
            return .empty
        }
    }

    func resolvedActions(handlers: HCDirectoryRowActionHandlers) -> HCDirectoryResolvedRowActions {
        var capabilities = HCDirectoryActionCapabilities(
            newSessionSymbol: handlers.newSessionSymbol,
            hasWorkspaceSettings: handlers.onWorkspaceSettings != nil,
            hasOpenHostDirectory: handlers.onOpenHostDirectory != nil,
            hasToggleWorkMode: handlers.onToggleWorkMode != nil,
            hasBindWorkspaceIm: handlers.onBindWorkspaceIm != nil,
            hasRenameSession: handlers.onRenameSession != nil,
            hasBindSessionIm: handlers.onBindSessionIm != nil
        )
        if case let .workspace(workspace, _) = self {
            capabilities.hasSetWorkspaceIcon = handlers.onSetWorkspaceIcon != nil
            capabilities.canArchiveWorkspace = handlers.onToggleArchiveWorkspace != nil
            capabilities.isWorkspaceArchived = handlers.isWorkspaceArchived?(workspace.jid) ?? false
        }
        if case let .session(workspace, session) = self {
            capabilities.isSessionRunning = handlers.isSessionRunning(workspace.jid, session)
            capabilities.isSessionStopping = handlers.isSessionStopping(workspace.jid, session)
        }
        return resolvedActions(capabilities: capabilities)
    }
}

enum HCWorkspaceDirectoryRowKind: Equatable, Sendable {
    case workspaceHeader(
        workspace: WorkspaceGroup,
        isProtectedHome: Bool,
        totalSessionCount: Int,
        hasRunning: Bool,
        isExpanded: Bool,
        isSearching: Bool
    )
    case loading(workspaceJid: String)
    case emptyPrompt(workspace: WorkspaceGroup)
    case session(workspace: WorkspaceGroup, session: SessionInfo)
    case workItemGroupHeader(
        workspace: WorkspaceGroup, totalCount: Int, runningCount: Int, runningLabel: String?,
        containsActive: Bool, isExpanded: Bool, isForceExpanded: Bool
    )
    case workItemSession(workspace: WorkspaceGroup, session: SessionInfo)
    case workItemGroupShowMore(workspaceJid: String, remaining: Int)
    case showMore(workspaceJid: String, remaining: Int)
    case collapse(workspaceJid: String, initialLimit: Int)
    /// Card feed: a collapsed workspace keeps its running sessions visible and folds the idle
    /// ones into this single row (「还有 N 个空闲」); tapping it expands the workspace.
    case idleFold(workspaceJid: String, count: Int, includesUnloaded: Bool)
}

struct HCWorkspaceDirectoryRow: Identifiable, Equatable, Sendable {
    let id: String
    let kind: HCWorkspaceDirectoryRowKind
    var nextWorkItemLimit: Int? = nil
    var fetchServerPageImmediately: Bool = false

    var swipeScope: HCWorkspaceDirectorySwipeScope {
        switch kind {
        case let .workspaceHeader(workspace, isProtectedHome, _, _, _, _):
            return .workspace(workspace: workspace, canDeleteAndPin: !isProtectedHome)
        case let .session(workspace, session), let .workItemSession(workspace, session):
            return .session(workspace: workspace, session: session)
        case .loading, .emptyPrompt, .showMore, .collapse, .idleFold, .workItemGroupHeader, .workItemGroupShowMore:
            return .disabled
        }
    }
}

/// Action callbacks for `HCDirectoryRowActionsModifier`, keeping call sites concise and
/// preserving per-session interrupt actions across both sidebar and Workspaces directory views.
struct HCDirectoryRowActionHandlers {
    let accentColor: Color
    var newSessionSymbol: String = "square.and.pencil"
    var onWorkspaceSettings: ((WorkspaceGroup) -> Void)? = nil
    var onSetWorkspaceIcon: ((WorkspaceGroup) -> Void)? = nil
    var onToggleArchiveWorkspace: ((WorkspaceGroup) -> Void)? = nil
    var isWorkspaceArchived: ((String) -> Bool)? = nil
    let onBrowseFiles: (WorkspaceGroup) -> Void
    var onOpenHostDirectory: ((WorkspaceGroup) -> Void)? = nil
    var onToggleWorkMode: ((WorkspaceGroup) -> Void)? = nil
    let onTogglePinWorkspace: (WorkspaceGroup) -> Void
    let onNewSession: (WorkspaceGroup) -> Void
    let onRenameWorkspace: (WorkspaceGroup) -> Void
    let onBindProfile: (WorkspaceGroup) -> Void
    var onBindWorkspaceIm: ((WorkspaceGroup) -> Void)? = nil
    let onDeleteWorkspace: (WorkspaceGroup) -> Void
    let isSessionRunning: (String, SessionInfo) -> Bool
    let isSessionStopping: (String, SessionInfo) -> Bool
    let onInterruptSession: (String, SessionInfo) -> Void
    let onTogglePinSession: (String, SessionInfo) -> Void
    var onRenameSession: ((String, SessionInfo) -> Void)? = nil
    var onBindSessionIm: ((String, SessionInfo) -> Void)? = nil
    let onDeleteSession: (String, SessionInfo) -> Void

    func invoke(_ id: HCDirectoryActionID, for scope: HCWorkspaceDirectorySwipeScope) {
        switch scope {
        case let .workspace(workspace, _):
            switch id {
            case .workspaceSettings: onWorkspaceSettings?(workspace)
            case .setWorkspaceIcon: onSetWorkspaceIcon?(workspace)
            case .toggleArchiveWorkspace:
                if HCWorkspaceArchivePartition.canArchive(workspace) { onToggleArchiveWorkspace?(workspace) }
            case .togglePinWorkspace: onTogglePinWorkspace(workspace)
            case .newSession: onNewSession(workspace)
            case .browseFiles: onBrowseFiles(workspace)
            case .openHostDirectory: onOpenHostDirectory?(workspace)
            case .toggleWorkMode: onToggleWorkMode?(workspace)
            case .renameWorkspace: onRenameWorkspace(workspace)
            case .bindProfile: onBindProfile(workspace)
            case .bindWorkspaceIm: onBindWorkspaceIm?(workspace)
            case .deleteWorkspace: onDeleteWorkspace(workspace)
            case .interruptSession, .togglePinSession, .renameSession, .bindSessionIm, .deleteSession:
                break
            }
        case let .session(workspace, session):
            switch id {
            case .interruptSession: onInterruptSession(workspace.jid, session)
            case .togglePinSession: onTogglePinSession(workspace.jid, session)
            case .renameSession: onRenameSession?(workspace.jid, session)
            case .bindSessionIm: onBindSessionIm?(workspace.jid, session)
            case .deleteSession: onDeleteSession(workspace.jid, session)
            case .workspaceSettings, .setWorkspaceIcon, .toggleArchiveWorkspace, .togglePinWorkspace, .newSession, .browseFiles,
                 .openHostDirectory, .toggleWorkMode, .renameWorkspace, .bindProfile,
                 .bindWorkspaceIm, .deleteWorkspace:
                break
            }
        case .disabled:
            break
        }
    }

    func tintColor(for tint: HCDirectoryActionTint) -> Color? {
        switch tint {
        case .none: return nil
        case .accent: return accentColor
        case .orange: return .orange
        case .red: return .red
        }
    }
}

/// Shared row-level swipe & context-menu modifier driven strictly by `HCWorkspaceDirectorySwipeScope`.
/// Used by `WorkspaceSessionSidebarView` so production action
/// isolation is enforced by the exact same `swipeScope` mapping covered in unit tests.
struct HCDirectoryRowActionsModifier: ViewModifier {
    let scope: HCWorkspaceDirectorySwipeScope
    let handlers: HCDirectoryRowActionHandlers

    /// Only tinted actions get `.tint`: an untinted button (delete) must keep the system role
    /// colour rather than inherit `.tint(nil)` semantics under the list's accent tint.
    @ViewBuilder
    private func swipeButton(for item: HCDirectoryRowActionItem) -> some View {
        let button = Button(role: item.isDestructive ? .destructive : nil) {
            handlers.invoke(item.id, for: scope)
        } label: {
            Label(item.title, systemImage: item.systemImage)
        }
        if let tint = handlers.tintColor(for: item.tint) {
            button.tint(tint).disabled(item.isDisabled)
        } else {
            button.disabled(item.isDisabled)
        }
    }

    @ViewBuilder
    private func menuItem(for item: HCDirectoryRowActionItem) -> some View {
        if item.followsDivider {
            Divider()
        }
        Button(role: item.isDestructive ? .destructive : nil) {
            handlers.invoke(item.id, for: scope)
        } label: {
            Label(item.title, systemImage: item.systemImage)
        }
        .disabled(item.isDisabled)
        if item.precedesDivider {
            Divider()
        }
    }

    func body(content: Content) -> some View {
        // Always attach the same modifier chain so `ForEach` rows never branch on `scope` and
        // SwiftUI `List` stays lazy; `.disabled` produces empty action arrays (no swipe/menu).
        let resolved = scope.resolvedActions(handlers: handlers)
        content
            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                ForEach(resolved.leadingSwipe) { item in
                    swipeButton(for: item)
                }
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                ForEach(resolved.trailingSwipe) { item in
                    swipeButton(for: item)
                }
            }
            .contextMenu {
                ForEach(resolved.contextMenu) { item in
                    menuItem(for: item)
                }
            }
    }
}

extension View {
    func hcDirectoryRowActions(
        for scope: HCWorkspaceDirectorySwipeScope,
        handlers: HCDirectoryRowActionHandlers
    ) -> some View {
        modifier(HCDirectoryRowActionsModifier(scope: scope, handlers: handlers))
    }
}

/// Pure sibling-row builder for the workspace directory `List`.
/// Emitting workspace headers and child sessions as flat sibling rows guarantees that SwiftUI
/// never propagates or merges workspace `.swipeActions` / `.contextMenu` onto child session rows.
enum HCWorkspaceDirectoryLayout {
    static func matchedSessions(
        in workspace: WorkspaceGroup,
        sessionsByWorkspace: [String: [SessionInfo]],
        trimmedQuery: String,
        activeSessionsOnly: Bool = false,
        isActive: (String, SessionInfo) -> Bool = { _, row in row.isRunning || row.status == "error" },
        isWorkspaceMatchedByQuery: (WorkspaceGroup) -> Bool = { _ in false },
        localHumanInteractionMs: [String: Int64] = [:]
    ) -> [SessionInfo] {
        matchedDirectorySessions(
            in: workspace, sessionsByWorkspace: sessionsByWorkspace, trimmedQuery: trimmedQuery,
            activeSessionsOnly: activeSessionsOnly, isActive: isActive,
            isWorkspaceMatchedByQuery: isWorkspaceMatchedByQuery,
            localHumanInteractionMs: localHumanInteractionMs
        ).filter {
            HCMultiTaskDelegationPolicy.shouldShowSessionInFeed($0, isSearching: !trimmedQuery.isEmpty)
        }
    }

    static func matchedDirectorySessions(
        in workspace: WorkspaceGroup,
        sessionsByWorkspace: [String: [SessionInfo]],
        trimmedQuery: String,
        runningOnly: Bool = false,
        activeSessionsOnly: Bool = false,
        isActive: (String, SessionInfo) -> Bool = { _, row in row.isRunning || row.status == "error" },
        isRunning: (String, SessionInfo) -> Bool = { _, session in session.isRunning },
        isWorkspaceMatchedByQuery: (WorkspaceGroup) -> Bool = { _ in false },
        localHumanInteractionMs: [String: Int64] = [:]
    ) -> [SessionInfo] {
        let loaded = HCWorkspaceHumanActivityPolicy.sortSessionsHumanFirst(
            sessionsByWorkspace[workspace.jid] ?? [],
            localHumanInteractionMs: localHumanInteractionMs,
            workspaceJid: workspace.jid
        )
        let sessions = loaded.filter {
            (!runningOnly || isRunning(workspace.jid, $0))
                && (!activeSessionsOnly || isActive(workspace.jid, $0))
        }
        guard !trimmedQuery.isEmpty else { return sessions }
        if workspace.name.localizedCaseInsensitiveContains(trimmedQuery)
            || workspace.folder.localizedCaseInsensitiveContains(trimmedQuery) || isWorkspaceMatchedByQuery(workspace) {
            return sessions
        }
        return sessions.filter {
            $0.name.localizedCaseInsensitiveContains(trimmedQuery)
                || $0.lastMessagePreview?.localizedCaseInsensitiveContains(trimmedQuery) == true
        }
    }

    static func rows(
        workspaces: [WorkspaceGroup],
        sessionsByWorkspace: [String: [SessionInfo]],
        trimmedQuery: String,
        isLoadingSessions: Bool,
        isWorkspaceExpanded: (String) -> Bool,
        visibleSessionLimit: (String) -> Int,
        initialSessionsPerWorkspace: Int,
        unloadedSessionCount: (String) -> Int = { _ in 0 },
        unloadedActiveSessionCount: (String) -> Int = { _ in 0 },
        foldsIdleWhenCollapsed: Bool = false,
        activeSessionsOnly: Bool = false,
        isActive: (String, SessionInfo) -> Bool = { _, row in row.isRunning || row.status == "error" },
        isRunning: (String, SessionInfo) -> Bool = { _, session in session.isRunning },
        keepsVisibleWhenFolded: (String, SessionInfo) -> Bool = { _, _ in false },
        isWorkspaceMatchedByQuery: (WorkspaceGroup) -> Bool = { _ in false },
        groupWorkItems: Bool = false,
        isRunningFilterActive: Bool = false,
        forceExpandWorkItems: Bool = false,
        activeSessionIdForWorkspace: (String) -> String? = { _ in nil },
        isWorkItemGroupExpanded: (String) -> Bool? = { _ in nil },
        workItemVisibleLimit: (String) -> Int = { _ in HCWorkItemSidebarGroupPolicy.defaultExpandedLimit },
        localHumanInteractionMs: [String: Int64] = [:]
    ) -> [HCWorkspaceDirectoryRow] {
        let isSearching = !trimmedQuery.isEmpty
        var result: [HCWorkspaceDirectoryRow] = []

        for workspace in workspaces {
            let isProtectedHome = (workspace.isHome == true) || (workspace.isMyHome == true)
            let jid = workspace.jid
            let allSessions = groupWorkItems ? matchedDirectorySessions(
                in: workspace, sessionsByWorkspace: sessionsByWorkspace, trimmedQuery: trimmedQuery,
                runningOnly: isRunningFilterActive,
                activeSessionsOnly: activeSessionsOnly, isActive: isActive,
                isRunning: isRunning,
                isWorkspaceMatchedByQuery: isWorkspaceMatchedByQuery,
                localHumanInteractionMs: localHumanInteractionMs
            ) : matchedSessions(
                in: workspace, sessionsByWorkspace: sessionsByWorkspace, trimmedQuery: trimmedQuery,
                activeSessionsOnly: activeSessionsOnly, isActive: isActive,
                isWorkspaceMatchedByQuery: isWorkspaceMatchedByQuery,
                localHumanInteractionMs: localHumanInteractionMs
            )
            let isExpanded = isSearching || isWorkspaceExpanded(jid)
            let unloaded: Int = {
                if isSearching { return 0 }
                let serverUnloaded = unloadedSessionCount(jid)
                if activeSessionsOnly {
                    let missingActive = unloadedActiveSessionCount(jid)
                    return missingActive > 0 ? min(missingActive, serverUnloaded) : 0
                }
                return serverUnloaded
            }()

            func listItems(_ sessions: [SessionInfo]) -> [HCWorkItemSidebarListItem] {
                groupWorkItems ? HCWorkItemSidebarGroupPolicy.listItems(from: sessions) : sessions.map { .session($0) }
            }

            func appendRows(_ items: [HCWorkItemSidebarListItem]) {
                for item in items {
                    switch item {
                    case let .session(session):
                        result.append(.init(id: "\(jid)#\(session.id)", kind: .session(workspace: workspace, session: session)))
                    case let .workItems(group):
                        let state = HCWorkItemSidebarGroupPolicy.displayState(
                            for: group, activeSessionId: activeSessionIdForWorkspace(jid), isSearching: isSearching,
                            runningOnly: isRunningFilterActive || forceExpandWorkItems,
                            userExpanded: isWorkItemGroupExpanded(jid), visibleLimit: workItemVisibleLimit(jid),
                            isRunning: { isRunning(jid, $0) }
                        )
                        result.append(.init(id: "ws-workers#\(jid)", kind: .workItemGroupHeader(
                            workspace: workspace, totalCount: group.count, runningCount: state.runningCount,
                            runningLabel: state.runningLabel, containsActive: state.containsActive,
                            isExpanded: state.isExpanded, isForceExpanded: state.isForceExpanded
                        )))
                        guard state.isExpanded else { continue }
                        for session in state.visibleSessions {
                            result.append(.init(
                                id: "\(jid)#\(session.id)", kind: .workItemSession(workspace: workspace, session: session)
                            ))
                        }
                        if state.hiddenCount > 0 {
                            result.append(.init(
                                id: "ws-workers-more#\(jid)",
                                kind: .workItemGroupShowMore(workspaceJid: jid, remaining: state.hiddenCount),
                                nextWorkItemLimit: state.nextVisibleLimit
                            ))
                        }
                    }
                }
            }

            result.append(
                HCWorkspaceDirectoryRow(
                    id: "ws-header#\(workspace.jid)",
                    kind: .workspaceHeader(
                        workspace: workspace,
                        isProtectedHome: isProtectedHome,
                        totalSessionCount: allSessions.count + unloaded,
                        hasRunning: allSessions.contains { isRunning(workspace.jid, $0) },
                        isExpanded: isExpanded,
                        isSearching: isSearching
                    )
                )
            )

            guard isExpanded else {
                if foldsIdleWhenCollapsed {
                    // Running sessions (same test as the header dot) and the caller's picks stay;
                    // sessions on an unloaded page cannot be kept and count as hidden.
                    let keptVisible = activeSessionsOnly ? allSessions : allSessions.filter {
                        isRunning(workspace.jid, $0) || keepsVisibleWhenFolded(workspace.jid, $0)
                    }
                    // Keep non-running attention/selected sessions (e.g. unread automation results)
                    // individually visible before any running background-task fold whose header only
                    // indicates running activity (FLP-505).
                    let attentionOrSelected = keptVisible.filter {
                        !isRunning(workspace.jid, $0) && keepsVisibleWhenFolded(workspace.jid, $0)
                    }
                    let attentionIds = Set(attentionOrSelected.map(\.id))
                    let remainingKept = keptVisible.filter { !attentionIds.contains($0.id) }
                    appendRows(attentionOrSelected.map { .session($0) } + listItems(remainingKept))
                    let hidden = allSessions.count - keptVisible.count + unloaded
                    if hidden > 0 {
                        result.append(
                            HCWorkspaceDirectoryRow(
                                id: "ws-idle#\(workspace.jid)",
                                kind: .idleFold(workspaceJid: workspace.jid, count: hidden, includesUnloaded: unloaded > 0)
                            )
                        )
                    }
                }
                continue
            }

            let items = listItems(allSessions)
            let limit = isSearching ? allSessions.count : visibleSessionLimit(jid)
            let visible = HCWorkItemSidebarGroupPolicy.visibleItems(items, conversationLimit: limit)
            let remaining = max(0, items.count - visible.count) + unloaded
            let isEmpty = groupWorkItems ? items.isEmpty : visible.isEmpty
            if isLoadingSessions && isEmpty {
                result.append(
                    HCWorkspaceDirectoryRow(
                        id: "ws-loading#\(workspace.jid)",
                        kind: .loading(workspaceJid: workspace.jid)
                    )
                )
            } else if isEmpty && remaining > 0 {
                result.append(
                    HCWorkspaceDirectoryRow(
                        id: "ws-more#\(workspace.jid)",
                        kind: .showMore(workspaceJid: workspace.jid, remaining: remaining),
                        fetchServerPageImmediately: activeSessionsOnly && unloaded > 0
                    )
                )
            } else if isEmpty {
                if activeSessionsOnly { continue }
                result.append(
                    HCWorkspaceDirectoryRow(
                        id: "ws-empty#\(workspace.jid)",
                        kind: .emptyPrompt(workspace: workspace)
                    )
                )
            } else {
                appendRows(visible)
                if remaining > 0 {
                    let locallyHidden = max(0, items.count - visible.count)
                    result.append(
                        HCWorkspaceDirectoryRow(
                            id: "ws-more#\(workspace.jid)",
                            kind: .showMore(workspaceJid: workspace.jid, remaining: remaining),
                            fetchServerPageImmediately: activeSessionsOnly && locallyHidden == 0 && unloaded > 0
                        )
                    )
                } else if !isSearching && HCWorkItemSidebarGroupPolicy.visibleItems(
                    items, conversationLimit: initialSessionsPerWorkspace
                ).count < items.count {
                    result.append(
                        HCWorkspaceDirectoryRow(
                            id: "ws-collapse#\(workspace.jid)",
                            kind: .collapse(workspaceJid: workspace.jid, initialLimit: initialSessionsPerWorkspace)
                        )
                    )
                }
            }
        }

        return result
    }

    @MainActor
    @discardableResult
    static func performShowMore(
        in workspaceJid: String,
        fetchServerPageImmediately: Bool,
        store: AppStore
    ) -> Task<Void, Never>? {
        if fetchServerPageImmediately {
            return store.taskScope.spawn { [weak store] in
                guard let store else { return }
                _ = await store.loadMoreSessions(workspaceJid: workspaceJid)
            }
        }
        store.showMoreSessions(in: workspaceJid)
        return nil
    }

    /// Splits the flat rows into one group per workspace (its header plus the rows under it), so
    /// the card feed can draw each workspace as its own inset card with the header above it.
    static func groups(_ rows: [HCWorkspaceDirectoryRow]) -> [HCWorkspaceDirectoryGroup] {
        var groups: [HCWorkspaceDirectoryGroup] = []
        for row in rows {
            if case .workspaceHeader = row.kind {
                groups.append(HCWorkspaceDirectoryGroup(header: row, rows: []))
            } else {
                assert(!groups.isEmpty, "rows() always emits a workspace header first")
                if !groups.isEmpty { groups[groups.count - 1].rows.append(row) }
            }
        }
        return groups
    }
}

/// One workspace in the card feed: its header row and the rows drawn inside its card.
struct HCWorkspaceDirectoryGroup: Identifiable, Equatable, Sendable {
    let header: HCWorkspaceDirectoryRow
    var rows: [HCWorkspaceDirectoryRow]
    var id: String { header.id }
}

enum WorkspaceScopeIconStyle: Equatable {
    case emoji(String)
    case badge(symbol: String, tint: Color, opacity: Double)

    static func resolve(
        _ icon: HCWorkspaceResolvedIcon,
        jid: String,
        isHome: Bool = false,
        palette: HappyClawPalette
    ) -> Self {
        _ = jid
        switch icon {
        case .emoji(let value):
            return .emoji(value)
        case .automatic(let kind):
            let symbol = isHome ? "house.fill" : kind.symbolName
            let tint = isHome ? palette.textPrimary.opacity(0.84) : palette.textSecondary
            return .badge(
                symbol: symbol, tint: tint,
                opacity: palette.isDark ? 0.14 : 0.08
            )
        }
    }
}

extension WorkspaceSidebarIcon {
    @ViewBuilder
    func scopeGlyph(palette: HappyClawPalette) -> some View {
        let icon = HCWorkspaceIconResolver.resolve(workspace, customIcon: customIcon, showsAgentAvatar: showsAgentAvatar)
        let isHome = workspace.isHome == true || workspace.isMyHome == true
        switch WorkspaceScopeIconStyle.resolve(icon, jid: workspace.jid, isHome: isHome, palette: palette) {
        case .emoji(let value):
            Text(value).hcFont(.body).lineLimit(1).accessibilityHidden(true)
        case let .badge(symbol, tint, opacity):
            Image(systemName: symbol)
                .hcFont(.caption, weight: .semibold)
                .foregroundStyle(tint)
                .frame(width: Self.glyphColumnWidth, height: Self.glyphColumnWidth)
                .background(tint.opacity(opacity), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .accessibilityHidden(true)
        }
    }
}
