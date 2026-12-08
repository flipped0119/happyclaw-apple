import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

enum HCWorkspaceDirectorySwipeScope: Equatable, Sendable {
    case workspace(workspace: WorkspaceGroup, canDeleteAndPin: Bool)
    case session(workspace: WorkspaceGroup, session: SessionInfo)
    case disabled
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
    case showMore(workspaceJid: String, remaining: Int)
    case collapse(workspaceJid: String, initialLimit: Int)
}

struct HCWorkspaceDirectoryRow: Identifiable, Equatable, Sendable {
    let id: String
    let kind: HCWorkspaceDirectoryRowKind

    var swipeScope: HCWorkspaceDirectorySwipeScope {
        switch kind {
        case let .workspaceHeader(workspace, isProtectedHome, _, _, _, _):
            return .workspace(workspace: workspace, canDeleteAndPin: !isProtectedHome)
        case let .session(workspace, session):
            return .session(workspace: workspace, session: session)
        case .loading, .emptyPrompt, .showMore, .collapse:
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
}

/// Shared row-level swipe & context-menu modifier driven strictly by `HCWorkspaceDirectorySwipeScope`.
/// Used by `WorkspaceSessionSidebarView` so production action
/// isolation is enforced by the exact same `swipeScope` mapping covered in unit tests.
struct HCDirectoryRowActionsModifier: ViewModifier {
    let scope: HCWorkspaceDirectorySwipeScope
    let handlers: HCDirectoryRowActionHandlers

    @ViewBuilder
    func body(content: Content) -> some View {
        switch scope {
        case let .workspace(workspace, canDeleteAndPin):
            content
                .swipeActions(edge: .leading, allowsFullSwipe: true) {
                    if canDeleteAndPin {
                        Button {
                            handlers.onTogglePinWorkspace(workspace)
                        } label: {
                            Label(
                                workspace.isPinned ? "取消置顶" : "置顶",
                                systemImage: workspace.isPinned ? "pin.slash.fill" : "pin.fill"
                            )
                        }
                        .tint(.orange)
                    }
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    if canDeleteAndPin {
                        Button(role: .destructive) {
                            handlers.onDeleteWorkspace(workspace)
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                    Button {
                        handlers.onRenameWorkspace(workspace)
                    } label: {
                        Label("重命名", systemImage: "pencil")
                    }
                    .tint(.orange)
                    Button {
                        handlers.onNewSession(workspace)
                    } label: {
                        Label("新会话", systemImage: handlers.newSessionSymbol)
                    }
                    .tint(handlers.accentColor)
                }
                .contextMenu {
                    if let onWorkspaceSettings = handlers.onWorkspaceSettings {
                        Button("工作区设置", systemImage: "gearshape") {
                            onWorkspaceSettings(workspace)
                        }
                    }
                    if canDeleteAndPin {
                        Button {
                            handlers.onTogglePinWorkspace(workspace)
                        } label: {
                            Label(
                                workspace.isPinned ? "取消置顶工作区" : "置顶工作区",
                                systemImage: workspace.isPinned ? "pin.slash" : "pin"
                            )
                        }
                    }
                    Button {
                        handlers.onNewSession(workspace)
                    } label: {
                        Label("新建会话", systemImage: handlers.newSessionSymbol)
                    }
                    Button("浏览工作区文件与目录", systemImage: "folder") {
                        handlers.onBrowseFiles(workspace)
                    }
                    if workspace.readOnly != true {
                        if workspace.executionMode != "container", let open = handlers.onOpenHostDirectory {
                            Button("在宿主机打开目录", systemImage: "arrow.up.forward.app") { open(workspace) }
                        }
                        if let toggle = handlers.onToggleWorkMode {
                            Button(
                                workspace.workMode == "multi" ? "切换为单任务模式" : "切换为多任务模式",
                                systemImage: workspace.workMode == "multi" ? "square" : "square.stack.3d.up"
                            ) { toggle(workspace) }
                        }
                    }
                    Button {
                        handlers.onRenameWorkspace(workspace)
                    } label: {
                        Label("重命名工作区", systemImage: "pencil")
                    }
                    if workspace.readOnly != true {
                        Button("绑定智能体档案", systemImage: "person.crop.square") {
                            handlers.onBindProfile(workspace)
                        }
                        if let onBindWorkspaceIm = handlers.onBindWorkspaceIm {
                            Button("绑定飞书 / IM 话题群", systemImage: "paperplane") {
                                onBindWorkspaceIm(workspace)
                            }
                        }
                    }
                    if canDeleteAndPin {
                        Divider()
                        Button(role: .destructive) {
                            handlers.onDeleteWorkspace(workspace)
                        } label: {
                            Label("删除工作区", systemImage: "trash")
                        }
                    }
                }

        case let .session(workspace, session):
            let sessionRunning = handlers.isSessionRunning(workspace.jid, session)
            let sessionStopping = handlers.isSessionStopping(workspace.jid, session)
            content
                .swipeActions(edge: .leading, allowsFullSwipe: true) {
                    Button {
                        handlers.onTogglePinSession(workspace.jid, session)
                    } label: {
                        Label(
                            session.isPinned ? "取消置顶" : "置顶",
                            systemImage: session.isPinned ? "pin.slash.fill" : "pin.fill"
                        )
                    }
                    .tint(.orange)
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    if sessionRunning || sessionStopping {
                        Button {
                            handlers.onInterruptSession(workspace.jid, session)
                        } label: {
                            Label(sessionStopping ? "停止中" : "中断", systemImage: "stop.circle.fill")
                        }
                        .tint(.red)
                        .disabled(sessionStopping)
                    }
                    Button(role: .destructive) {
                        handlers.onDeleteSession(workspace.jid, session)
                    } label: {
                        Label("删除", systemImage: "trash")
                    }
                    if let onRenameSession = handlers.onRenameSession {
                        Button {
                            onRenameSession(workspace.jid, session)
                        } label: {
                            Label("重命名", systemImage: "pencil")
                        }
                        .tint(handlers.accentColor)
                    }
                }
                .contextMenu {
                    if sessionRunning || sessionStopping {
                        Button {
                            handlers.onInterruptSession(workspace.jid, session)
                        } label: {
                            Label(sessionStopping ? "正在停止…" : "中断当前生成", systemImage: "stop.circle")
                        }
                        .disabled(sessionStopping)
                        Divider()
                    }
                    Button {
                        handlers.onTogglePinSession(workspace.jid, session)
                    } label: {
                        Label(
                            session.isPinned ? "取消置顶会话" : "置顶会话",
                            systemImage: session.isPinned ? "pin.slash" : "pin"
                        )
                    }
                    if let onRenameSession = handlers.onRenameSession {
                        Button {
                            onRenameSession(workspace.jid, session)
                        } label: {
                            Label("重命名会话", systemImage: "pencil")
                        }
                    }
                    if workspace.readOnly != true, session.isImBindable, let onBindSessionIm = handlers.onBindSessionIm {
                        Button {
                            onBindSessionIm(workspace.jid, session)
                        } label: {
                            Label("飞书 / IM 绑定", systemImage: "paperplane")
                        }
                    }
                    Button(role: .destructive) {
                        handlers.onDeleteSession(workspace.jid, session)
                    } label: {
                        Label("删除会话", systemImage: "trash")
                    }
                }

        case .disabled:
            content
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
        trimmedQuery: String
    ) -> [SessionInfo] {
        let isSearching = !trimmedQuery.isEmpty
        let sessions = (sessionsByWorkspace[workspace.jid] ?? []).filter {
            HCMultiTaskDelegationPolicy.shouldShowSessionInFeed($0, isSearching: isSearching)
        }
        guard isSearching else { return sessions }
        if workspace.name.lowercased().contains(trimmedQuery)
            || workspace.folder.lowercased().contains(trimmedQuery) {
            return sessions
        }
        return sessions.filter {
            $0.name.lowercased().contains(trimmedQuery)
                || ($0.lastMessagePreview?.lowercased().contains(trimmedQuery) ?? false)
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
        unloadedSessionCount: (String) -> Int = { _ in 0 }
    ) -> [HCWorkspaceDirectoryRow] {
        let isSearching = !trimmedQuery.isEmpty
        var result: [HCWorkspaceDirectoryRow] = []

        for workspace in workspaces {
            let isProtectedHome = (workspace.isHome == true) || (workspace.isMyHome == true)
            let allSessions = matchedSessions(
                in: workspace,
                sessionsByWorkspace: sessionsByWorkspace,
                trimmedQuery: trimmedQuery
            )
            let isExpanded = isSearching || isWorkspaceExpanded(workspace.jid)
            let limit = isSearching ? allSessions.count : visibleSessionLimit(workspace.jid)
            let visibleSessions = Array(allSessions.prefix(limit))
            // Sessions on server pages not loaded yet count as "more" (search loads every page).
            let unloaded = isSearching ? 0 : unloadedSessionCount(workspace.jid)
            let remaining = max(0, allSessions.count - visibleSessions.count) + unloaded

            result.append(
                HCWorkspaceDirectoryRow(
                    id: "ws-header#\(workspace.jid)",
                    kind: .workspaceHeader(
                        workspace: workspace,
                        isProtectedHome: isProtectedHome,
                        totalSessionCount: allSessions.count + unloaded,
                        hasRunning: allSessions.contains(where: \.isRunning),
                        isExpanded: isExpanded,
                        isSearching: isSearching
                    )
                )
            )

            guard isExpanded else { continue }

            if isLoadingSessions && visibleSessions.isEmpty {
                result.append(
                    HCWorkspaceDirectoryRow(
                        id: "ws-loading#\(workspace.jid)",
                        kind: .loading(workspaceJid: workspace.jid)
                    )
                )
            } else if visibleSessions.isEmpty {
                result.append(
                    HCWorkspaceDirectoryRow(
                        id: "ws-empty#\(workspace.jid)",
                        kind: .emptyPrompt(workspace: workspace)
                    )
                )
            } else {
                for session in visibleSessions {
                    result.append(
                        HCWorkspaceDirectoryRow(
                            id: "\(workspace.jid)#\(session.id)",
                            kind: .session(workspace: workspace, session: session)
                        )
                    )
                }

                if remaining > 0 {
                    result.append(
                        HCWorkspaceDirectoryRow(
                            id: "ws-more#\(workspace.jid)",
                            kind: .showMore(workspaceJid: workspace.jid, remaining: remaining)
                        )
                    )
                } else if !isSearching && allSessions.count > initialSessionsPerWorkspace {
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
}
