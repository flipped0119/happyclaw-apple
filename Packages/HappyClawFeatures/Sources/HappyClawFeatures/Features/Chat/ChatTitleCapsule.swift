import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Pure layout & accessibility rules for `ChatTitleCapsule` so narrow columns, iPhone Duo,
/// and VoiceOver labels stay deterministic and unit-tested.
enum ChatTitleCapsuleLayout {
    /// Maximum capsule width so long titles stay generous while never colliding with leading back /
    /// sidebar controls or trailing toolbar buttons across regular and compact layouts.
    ///
    /// - Regular width (iPad / unfolded Duo): `320pt`.
    /// - Compact width with vertical system toolbar (folded Duo outer screen, where `<` and
    ///   trailing actions relocate to the vertical side rail leaving the top bar clear): `320pt`.
    /// - Standard compact iPhone (leading back + trailing buttons share the top bar): `220pt`.
    static func maxWidth(isRegularWidth: Bool, hasVerticalSystemToolbar: Bool) -> CGFloat {
        if isRegularWidth || hasVerticalSystemToolbar { return 320 }
        return 220
    }

    /// Caps the width proposed to the capsule button so long titles truncate cleanly at `maxWidth`
    /// (or narrower if the navigation bar proposes less), without ever stretching short titles.
    static func cappedProposedWidth(proposedWidth: CGFloat?, maxWidth: CGFloat) -> CGFloat {
        let safeMax = maxWidth.isFinite ? max(0, maxWidth) : 0
        guard let proposedWidth, proposedWidth.isFinite else { return safeMax }
        return min(max(0, proposedWidth), safeMax)
    }

    /// Resolves the final rendered width by hugging the child's intrinsic fit up to the capped limit.
    static func resolvedWidth(fittedWidth: CGFloat, proposedWidth: CGFloat?, maxWidth: CGFloat) -> CGFloat {
        let limit = cappedProposedWidth(proposedWidth: proposedWidth, maxWidth: maxWidth)
        let safeFitted = fittedWidth.isFinite ? max(0, fittedWidth) : 0
        return min(safeFitted, limit)
    }

    static func accessibilityLabel(sessionName: String?, workspaceName: String?) -> String {
        let trimmedSession = sessionName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedWorkspace = workspaceName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedSession = trimmedSession.isEmpty ? "新对话" : trimmedSession
        if trimmedWorkspace.isEmpty {
            return "切换工作区与会话，当前会话：\(resolvedSession)"
        }
        return "切换工作区与会话，当前会话：\(resolvedSession)，工作区：\(trimmedWorkspace)"
    }
}

/// Hugs the child's intrinsic width while capping it at `min(proposed, maxWidth)`, unlike
/// `.frame(maxWidth:)` which expands short titles to fill a wider toolbar proposal.
struct ChatTitleCappedWidthLayout: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        let widthLimit = ChatTitleCapsuleLayout.cappedProposedWidth(
            proposedWidth: proposal.width,
            maxWidth: maxWidth
        )
        let fitted = subview.sizeThatFits(
            ProposedViewSize(width: widthLimit, height: proposal.height)
        )
        return CGSize(
            width: ChatTitleCapsuleLayout.resolvedWidth(
                fittedWidth: fitted.width,
                proposedWidth: proposal.width,
                maxWidth: maxWidth
            ),
            height: fitted.height
        )
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard let subview = subviews.first else { return }
        subview.place(
            at: CGPoint(x: bounds.midX, y: bounds.midY),
            anchor: .center,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
        )
    }
}

/// Pure builder for `ChatTitleCapsule`'s native long-press quick-switch `.contextMenu` (FLP-500).
/// Kept outside `#if canImport(UIKit)` so macOS SwiftPM tests verify exact grouping, caps,
/// cross-workspace subtitles, and deduplication deterministically.
enum ChatTitleCapsuleMenuPolicy {
    static let maxActiveItems = 5
    static let maxRecentItems = 5

    enum ItemKind: Equatable, Sendable {
        case previous
        case pending
        case running
        case recent
    }

    struct MenuItem: Identifiable, Equatable, Sendable {
        let id: String
        let workspaceJid: String
        let sessionId: String
        let title: String
        let subtitle: String?
        let systemImage: String
        let kind: ItemKind

        var reference: HCSessionReference {
            HCSessionReference(workspaceJid: workspaceJid, sessionId: sessionId)
        }
    }

    struct MenuModel: Equatable, Sendable {
        let previousSession: MenuItem?
        let activeSessions: [MenuItem]
        let recentSessions: [MenuItem]
        let canCreateSessionInCurrentWorkspace: Bool
    }

    static func build(
        workspaces: [WorkspaceGroup],
        sessionsByWorkspace: [String: [SessionInfo]],
        currentWorkspaceJid: String?,
        currentSessionId: String?,
        mru: HCSessionMRUHistory,
        runningKeys: Set<String>,
        pendingKeys: Set<String>
    ) -> MenuModel {
        let currentRef: HCSessionReference? = {
            guard let ws = currentWorkspaceJid, let sid = currentSessionId else { return nil }
            return HCSessionReference(workspaceJid: ws, sessionId: sid)
        }()

        var sessionsByRef: [HCSessionReference: (WorkspaceGroup, SessionInfo)] = [:]
        for ws in workspaces {
            for sess in sessionsByWorkspace[ws.jid] ?? [] {
                sessionsByRef[HCSessionReference(workspaceJid: ws.jid, sessionId: sess.id)] = (ws, sess)
            }
        }

        let previousRef = mru.previousSession(excludingCurrent: currentRef) { sessionsByRef[$0] != nil }
        let previousItem: MenuItem? = previousRef.flatMap { ref in
            guard let (ws, sess) = sessionsByRef[ref] else { return nil }
            let key = ref.runtimeKey
            let statusLabel: String? = if pendingKeys.contains(key) {
                "待处理"
            } else if runningKeys.contains(key) {
                "运行中"
            } else {
                nil
            }
            let workspaceLabel = ws.jid != currentWorkspaceJid ? ws.name : nil
            let subtitle: String? = switch (workspaceLabel, statusLabel) {
            case let (wsName?, status?): "\(wsName) · \(status)"
            case let (wsName?, nil): wsName
            case let (nil, status?): status
            case (nil, nil): nil
            }
            return MenuItem(
                id: "prev::\(ws.jid)::\(sess.id)",
                workspaceJid: ws.jid,
                sessionId: sess.id,
                title: "切回上一会话：\(sess.name)",
                subtitle: subtitle,
                systemImage: "arrow.uturn.backward",
                kind: .previous
            )
        }

        let sections = QuickWorkspaceSwitcherQuickSectionsPolicy.buildSections(
            workspaces: workspaces,
            sessionsByWorkspace: sessionsByWorkspace,
            current: currentRef,
            mru: mru,
            runningKeys: runningKeys,
            pendingKeys: pendingKeys,
            activeLimit: maxActiveItems,
            recentLimit: 0,
            excludeCurrentFromActive: true,
            additionalExcludedActiveRefs: previousRef.map { [$0] } ?? []
        )

        let activeItems: [MenuItem] = sections.activeEntries.map { entry in
            let isPending = entry.status == .pending
            let statusText = isPending ? "待处理" : "运行中"
            let subtitle = entry.workspace.jid != currentWorkspaceJid
                ? "\(entry.workspace.name) · \(statusText)"
                : statusText
            return MenuItem(
                id: "active::\(entry.workspace.jid)::\(entry.session.id)",
                workspaceJid: entry.workspace.jid,
                sessionId: entry.session.id,
                title: entry.session.name,
                subtitle: subtitle,
                systemImage: isPending ? "exclamationmark.circle.fill" : "play.circle.fill",
                kind: isPending ? .pending : .running
            )
        }

        var excludedRecentRefs = Set(activeItems.map(\.reference))
        if let previousRef {
            excludedRecentRefs.insert(previousRef)
        }
        if let currentRef {
            excludedRecentRefs.insert(currentRef)
        }

        var recentItems: [MenuItem] = []
        recentItems.reserveCapacity(maxRecentItems)
        for ref in mru.entries {
            guard !excludedRecentRefs.contains(ref),
                  let (ws, sess) = sessionsByRef[ref] else { continue }
            recentItems.append(
                MenuItem(
                    id: "recent::\(ws.jid)::\(sess.id)",
                    workspaceJid: ws.jid,
                    sessionId: sess.id,
                    title: sess.name,
                    subtitle: ws.name,
                    systemImage: "clock",
                    kind: .recent
                )
            )
            if recentItems.count == maxRecentItems { break }
        }

        let resolvedWorkspaceJid = currentWorkspaceJid ?? workspaces.first?.jid
        return MenuModel(
            previousSession: previousItem,
            activeSessions: activeItems,
            recentSessions: recentItems,
            canCreateSessionInCurrentWorkspace: resolvedWorkspaceJid != nil
        )
    }
}

#if canImport(UIKit)
/// Pure-value context-menu body extracted to keep `ChatTitleCapsule.body` shallow and avoid any
/// extra `@Environment(AppStore.self)` site.
private struct ChatTitleCapsuleContextMenuContent: View {
    let menu: ChatTitleCapsuleMenuPolicy.MenuModel
    let onSelectSession: (String, String) -> Void
    let onCreateSession: () -> Void
    let onOpenAllWorkspaces: () -> Void

    var body: some View {
        if let previous = menu.previousSession {
            menuButton(for: previous)
        }
        if !menu.activeSessions.isEmpty {
            Section("运行中 / 待处理") {
                ForEach(menu.activeSessions) { item in
                    menuButton(for: item)
                }
            }
        }
        if !menu.recentSessions.isEmpty {
            Section("最近会话") {
                ForEach(menu.recentSessions) { item in
                    menuButton(for: item)
                }
            }
        }
        Divider()
        if menu.canCreateSessionInCurrentWorkspace {
            Button {
                onCreateSession()
            } label: {
                Label("新建会话…", systemImage: "plus.bubble")
            }
        }
        Button {
            onOpenAllWorkspaces()
        } label: {
            Label("查看全部工作区…", systemImage: "square.grid.2x2")
        }
    }

    private func menuButton(for item: ChatTitleCapsuleMenuPolicy.MenuItem) -> some View {
        Button {
            onSelectSession(item.workspaceJid, item.sessionId)
        } label: {
            Text(item.title)
            if let subtitle = item.subtitle {
                Text(subtitle)
            }
            Image(systemName: item.systemImage)
        }
    }
}

/// Native Liquid Glass navigation-bar title capsule for chat detail screens.
///
/// Uses genuine `.buttonStyle(.glass)` + `.buttonBorderShape(.capsule)` (falling back to native
/// `.bordered` under Reduce Transparency) wrapped in `ChatTitleCappedWidthLayout` so short titles
/// stay compact while long titles expand gracefully up to the layout cap without colliding with
/// system toolbar controls. Long-pressing presents a zero-sheet native quick-switch context menu.
struct ChatTitleCapsule: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.hcToolbarVerticalEdge) private var toolbarVerticalEdge

    private var isRegularWidth: Bool { horizontalSizeClass == .regular }
    private var sessionName: String { scene.selectedSession?.name ?? "新对话" }
    private var workspaceName: String { scene.selectedWorkspace?.name ?? "HappyClaw" }
    private var maxCapsuleWidth: CGFloat {
        ChatTitleCapsuleLayout.maxWidth(
            isRegularWidth: isRegularWidth,
            hasVerticalSystemToolbar: toolbarVerticalEdge != nil
        )
    }

    var body: some View {
        ChatTitleCappedWidthLayout(maxWidth: maxCapsuleWidth) {
            Button {
                HCHaptics.selection()
                scene.showQuickSwitcher = true
            } label: {
                VStack(spacing: 1) {
                    HStack(spacing: 4) {
                        Text(sessionName)
                            .hcFont(.meta, weight: .semibold)
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Image(systemName: "chevron.down")
                            .hcFont(.micro, weight: .semibold)
                            .foregroundStyle(palette.textMuted)
                    }
                    ChatConnectionSubtitle(workspaceName: workspaceName)
                }
                .padding(.horizontal, 4)
            }
            .hcNativeGlassButtonStyle(prominent: false, shape: .capsule)
            .controlSize(.small)
            .contextMenu {
                ChatTitleCapsuleContextMenuContent(
                    menu: buildContextMenuModel(),
                    onSelectSession: { workspaceJid, sessionId in
                        switchToSession(workspaceJid: workspaceJid, sessionId: sessionId)
                    },
                    onCreateSession: {
                        createSessionInCurrentWorkspace()
                    },
                    onOpenAllWorkspaces: {
                        HCHaptics.selection()
                        scene.requestOpenQuickSwitcher()
                    }
                )
            }
            .accessibilityLabel(
                ChatTitleCapsuleLayout.accessibilityLabel(
                    sessionName: scene.selectedSession?.name,
                    workspaceName: scene.selectedWorkspace?.name
                )
            )
            .accessibilityHint("轻点打开切换器，长按快速切换会话")
            .accessibilityValue(store.wsConnected ? "已连接" : "重连中")
            .accessibilityIdentifier("chat-title-capsule")
        }
        .onChange(of: scene.activeSessionKey, initial: true) { _, _ in
            HCSessionSwitchHistoryStore.shared.recordActiveSession(for: scene)
        }
    }

    private func buildContextMenuModel() -> ChatTitleCapsuleMenuPolicy.MenuModel {
        let signals = HCSessionQuickSwitchSignals.collect(from: store)
        return ChatTitleCapsuleMenuPolicy.build(
            workspaces: store.workspaces,
            sessionsByWorkspace: store.sessionsByWorkspace,
            currentWorkspaceJid: scene.selectedWorkspaceJid,
            currentSessionId: scene.selectedSessionId,
            mru: HCSessionSwitchHistoryStore.shared.history(for: scene),
            runningKeys: signals.runningKeys,
            pendingKeys: signals.pendingKeys
        )
    }

    private func switchToSession(workspaceJid: String, sessionId: String) {
        let target = HCSessionReference(workspaceJid: workspaceJid, sessionId: sessionId)
        guard HCSessionQuickSwitchSignals.isValidSession(target, in: store) else {
            store.showToast("该会话已不存在")
            return
        }
        HCHaptics.selection()
        HCSessionSwitchHistoryStore.shared.recordTransition(
            in: scene,
            toWorkspaceJid: workspaceJid,
            sessionId: sessionId
        )
        scene.openSessionFromUserAction(
            workspaceJid: workspaceJid,
            sessionId: sessionId,
            switchToChat: true
        )
    }

    private func createSessionInCurrentWorkspace() {
        guard let wsJid = scene.selectedWorkspaceJid ?? store.workspaces.first?.jid else { return }
        HCHaptics.light()
        scene.selectedTab = .chat
        scene.newSessionWorkspaceJid = wsJid
    }
}
#endif
