import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Pure layout & typography invariants for `QuickWorkspaceSwitcherSheet` (FLP-498):
/// - Flattens all workspaces and expanded sessions into a single grouped section so collapsed
///   workspaces sit at uniform ~44–48pt row spacing with zero empty-section voids.
/// - Enforces clear primary > secondary typography (`workspaceTitlePointSize > sessionTitlePointSize`).
/// - Reserves a constant trailing menu column width even for protected Home workspaces so every
///   row's `+` button aligns on a single vertical axis.
enum QuickWorkspaceSwitcherLayoutPolicy {
    static let trailingButtonWidth: CGFloat = 36
    static let rowMinHeight: CGFloat = 44
    static let childSessionLeadingIndent: CGFloat = 26
    /// Nominal Dynamic Type base point sizes confirming workspace header > child session > preview.
    static let workspaceTitlePointSize: CGFloat = 15   // .subheadline.weight(.semibold)
    static let sessionTitlePointSize: CGFloat = 13     // .footnote
    static let sessionPreviewPointSize: CGFloat = 11   // .caption2

    static func trailingMenuSlotWidth(isProtectedHome: Bool) -> CGFloat {
        // Reserve identical width for both Home and non-Home workspaces so `+` never shifts right.
        trailingButtonWidth
    }

    enum FlatRow: Identifiable {
        case workspaceHeader(workspace: WorkspaceGroup, isProtectedHome: Bool, sessionCount: Int, isExpanded: Bool)
        case emptyNewSession(workspace: WorkspaceGroup)
        case session(workspace: WorkspaceGroup, session: SessionInfo)
        case showMore(workspace: WorkspaceGroup, remaining: Int)
        case collapse(workspace: WorkspaceGroup, initialLimit: Int)

        var id: String {
            switch self {
            case let .workspaceHeader(ws, _, _, _): return "ws::\(ws.jid)"
            case let .emptyNewSession(ws): return "empty::\(ws.jid)"
            case let .session(ws, sess): return "sess::\(ws.jid)::\(sess.id)"
            case let .showMore(ws, _): return "more::\(ws.jid)"
            case let .collapse(ws, _): return "collapse::\(ws.jid)"
            }
        }
    }

    static func orderedWorkspaces(
        _ workspaces: [WorkspaceGroup],
        sessionsByWorkspace: [String: [SessionInfo]],
        localWorkspaceInteractionMs: [String: Int64] = [:],
        customOrder: [String] = []
    ) -> [WorkspaceGroup] {
        HCWorkspaceHumanActivityPolicy.sortWorkspacesByHumanActivity(
            workspaces: workspaces,
            sessionsByWorkspace: sessionsByWorkspace,
            localHumanInteractionMs: localWorkspaceInteractionMs,
            customOrder: customOrder
        )
    }

    static func orderedSessions(
        in workspaceJid: String,
        sessions: [SessionInfo],
        localSessionInteractionMs: [String: Int64] = [:]
    ) -> [SessionInfo] {
        HCWorkspaceHumanActivityPolicy.sortSessionsHumanFirst(
            sessions,
            localHumanInteractionMs: localSessionInteractionMs,
            workspaceJid: workspaceJid
        )
    }

    static func flattenedRows(
        workspaces: [WorkspaceGroup],
        isSearching: Bool,
        isWorkspaceExpanded: (String) -> Bool,
        matchedSessions: (WorkspaceGroup) -> [SessionInfo],
        visibleLimit: (String) -> Int,
        unloadedCount: (String) -> Int,
        initialSessionsPerWorkspace: Int,
        selectedSession: HCSessionReference? = nil
    ) -> [FlatRow] {
        var rows: [FlatRow] = []
        for ws in workspaces {
            let isProtectedHome = (ws.isHome == true) || (ws.isMyHome == true)
            let allSessions = matchedSessions(ws)
            let isExpanded = isSearching || isWorkspaceExpanded(ws.jid)
            rows.append(.workspaceHeader(
                workspace: ws,
                isProtectedHome: isProtectedHome,
                sessionCount: allSessions.count,
                isExpanded: isExpanded
            ))
            guard isExpanded else { continue }
            let limit = isSearching ? allSessions.count : visibleLimit(ws.jid)
            var visible = Array(allSessions.prefix(limit))
            if !isSearching,
               let selectedSession,
               selectedSession.workspaceJid == ws.jid,
               !visible.contains(where: { $0.id == selectedSession.sessionId }),
               let selectedInfo = allSessions.first(where: { $0.id == selectedSession.sessionId }) {
                visible.append(selectedInfo)
            }
            let remaining = max(0, allSessions.count - visible.count) + (isSearching ? 0 : unloadedCount(ws.jid))
            if visible.isEmpty {
                rows.append(.emptyNewSession(workspace: ws))
            } else {
                for sess in visible {
                    rows.append(.session(workspace: ws, session: sess))
                }
                if remaining > 0 {
                    rows.append(.showMore(workspace: ws, remaining: remaining))
                } else if !isSearching && allSessions.count > initialSessionsPerWorkspace {
                    rows.append(.collapse(workspace: ws, initialLimit: initialSessionsPerWorkspace))
                }
            }
        }
        return rows
    }
}

/// Lightweight pulsing dot for running / pending quick-switch rows (zero Timers / TimelineView).
private struct QuickSwitcherStatusDot: View {
    let status: QuickWorkspaceSwitcherQuickSectionsPolicy.ActiveStatus
    let palette: HappyClawPalette
    let reduceMotion: Bool

    var body: some View {
        let color = status == .pending ? palette.warning : palette.success
        Image(systemName: "circle.fill")
            .hcScaledFont(size: 8)
            .foregroundStyle(color)
            .symbolEffect(.pulse, options: .repeating, isActive: !reduceMotion)
            .frame(width: 14, height: 14)
            .accessibilityLabel(status == .pending ? "待处理" : "运行中")
    }
}

struct QuickWorkspaceSwitcherSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss

    @State private var searchText = ""
    @State private var workspacePendingDelete: WorkspaceGroup?

    private var trimmedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var currentReference: HCSessionReference? {
        guard let wsJid = scene.selectedWorkspaceJid,
              let sid = scene.selectedSessionId else { return nil }
        return HCSessionReference(workspaceJid: wsJid, sessionId: sid)
    }

    var body: some View {
        let avatars = HCWorkspaceIconResolver.avatarJids(in: store.workspaces)
        let query = trimmedQuery
        let isSearching = !query.isEmpty
        let currentRef = currentReference
        let signals = HCSessionQuickSwitchSignals.collect(from: store)
        let humanMaps = HCSessionSwitchHistoryStore.shared.humanInteractionMaps(for: store, account: scene.accountSession)
        let savedCustomOrder = HCSessionSwitchHistoryStore.savedCustomWorkspaceOrder(for: store, account: scene.accountSession)
        let orderedWorkspaces = QuickWorkspaceSwitcherLayoutPolicy.orderedWorkspaces(
            store.workspaces,
            sessionsByWorkspace: store.sessionsByWorkspace,
            localWorkspaceInteractionMs: humanMaps.workspaces,
            customOrder: savedCustomOrder
        )
        let orderedSessionsByWorkspace: [String: [SessionInfo]] = Dictionary(
            orderedWorkspaces.map { ws in
                (
                    ws.jid,
                    QuickWorkspaceSwitcherLayoutPolicy.orderedSessions(
                        in: ws.jid,
                        sessions: store.sessionsByWorkspace[ws.jid] ?? [],
                        localSessionInteractionMs: humanMaps.sessions
                    )
                )
            },
            uniquingKeysWith: { _, latest in latest }
        )
        let quickSections: QuickWorkspaceSwitcherQuickSectionsPolicy.Sections = isSearching
            ? QuickWorkspaceSwitcherQuickSectionsPolicy.Sections(activeEntries: [], recentEntries: [])
            : QuickWorkspaceSwitcherQuickSectionsPolicy.buildSections(
                workspaces: orderedWorkspaces,
                sessionsByWorkspace: orderedSessionsByWorkspace,
                current: currentRef,
                mru: HCSessionSwitchHistoryStore.shared.history(for: scene),
                runningKeys: signals.runningKeys,
                pendingKeys: signals.pendingKeys
            )
        let workspaces = filteredWorkspaces(from: orderedWorkspaces, sessionsByWorkspace: orderedSessionsByWorkspace)
        let flatRows = QuickWorkspaceSwitcherLayoutPolicy.flattenedRows(
            workspaces: workspaces,
            isSearching: isSearching,
            isWorkspaceExpanded: { scene.isWorkspaceExpanded($0) },
            matchedSessions: { matchedSessions(in: $0, sessionsByWorkspace: orderedSessionsByWorkspace) },
            visibleLimit: { store.visibleSessionLimit(for: $0) },
            unloadedCount: { store.unloadedSessionCount(in: $0) },
            initialSessionsPerWorkspace: AppStore.initialSessionsPerWorkspace,
            selectedSession: currentRef
        )
        let hasQuickSections = !quickSections.activeEntries.isEmpty || !quickSections.recentEntries.isEmpty
        NavigationStack {
            List {
                if !isSearching, !quickSections.activeEntries.isEmpty {
                    Section {
                        ForEach(quickSections.activeEntries) { entry in
                            activeQuickRow(entry)
                        }
                    } header: {
                        Text("运行中与待处理")
                            .hcFont(.micro, weight: .semibold)
                            .foregroundStyle(palette.textSecondary)
                            .textCase(nil)
                    }
                }

                if !isSearching, !quickSections.recentEntries.isEmpty {
                    Section {
                        ForEach(quickSections.recentEntries) { entry in
                            recentQuickRow(entry)
                        }
                    } header: {
                        Text("最近切换")
                            .hcFont(.micro, weight: .semibold)
                            .foregroundStyle(palette.textSecondary)
                            .textCase(nil)
                    }
                }

                if !flatRows.isEmpty {
                    // Single compact section eliminates the ~70–80pt empty-section voids between
                    // collapsed workspaces under `.insetGrouped` while preserving smooth expansion.
                    Section {
                        ForEach(flatRows) { row in
                            switcherFlatRowView(row, avatars: avatars, signals: signals)
                        }
                    } header: {
                        if !isSearching && hasQuickSections {
                            Text("工作区")
                                .hcFont(.micro, weight: .semibold)
                                .foregroundStyle(palette.textSecondary)
                                .textCase(nil)
                        }
                    }
                }
            }
            .hcGroupedListStyle()
            .accessibilityIdentifier("quick-workspace-switcher-list")
            .overlay {
                if isSearching && workspaces.isEmpty {
                    ContentUnavailableView(
                        "没有匹配「\(searchText.trimmingCharacters(in: .whitespacesAndNewlines))」的工作区或会话",
                        systemImage: "magnifyingglass",
                        description: Text("换个关键字试试，或检查工作区名称与会话标题。")
                    )
                }
            }
            // 半屏（.medium）时系统把搜索框放在底部工具栏，会盖住列表最后一行；固定放在导航栏下方。
            #if canImport(UIKit)
            .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索工作区或会话")
            #else
            .searchable(text: $searchText, prompt: "搜索工作区或会话")
            #endif
            .onSubmit(of: .search) {
                submitFirstSearchMatch(in: flatRows)
            }
            .onAppear {
                HCSessionSwitchHistoryStore.shared.recordActiveSession(for: scene)
                if let currentWs = scene.selectedWorkspaceJid,
                   !scene.isWorkspaceExpanded(currentWs) {
                    scene.expandedWorkspaces.insert(currentWs)
                }
            }
            .task(id: !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                // Search must cover sessions on server pages that are not loaded yet.
                if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    await store.loadAllSessionPages()
                }
            }
            .navigationTitle("切换会话")
            #if canImport(UIKit)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                HCSheetClose { dismiss() }
            }
            .hcConfirmationDialog(
                "删除工作区「\(workspacePendingDelete?.name ?? "")」？",
                item: $workspacePendingDelete,
                titleVisibility: .visible
            ) { target in
                Button("删除工作区", role: .destructive) {
                    Task { await store.deleteWorkspace(jid: target.jid) }
                }
                Button("取消", role: .cancel) {}
            } message: { _ in
                Text("将永久删除该工作区及其下的会话记录，此操作不可撤销。")
            }
        }
    }

    private func selectSessionAndDismiss(workspaceJid: String, sessionId: String) {
        let target = HCSessionReference(workspaceJid: workspaceJid, sessionId: sessionId)
        guard HCSessionQuickSwitchSignals.isValidSession(target, in: store) else {
            dismiss()
            store.showToast("该会话已不存在")
            return
        }
        HCHaptics.selection()
        HCSessionSwitchHistoryStore.shared.recordTransition(
            in: scene,
            toWorkspaceJid: workspaceJid,
            sessionId: sessionId
        )
        dismiss()
        scene.openSessionFromUserAction(
            workspaceJid: workspaceJid,
            sessionId: sessionId,
            switchToChat: true
        )
    }

    private func submitFirstSearchMatch(in flatRows: [QuickWorkspaceSwitcherLayoutPolicy.FlatRow]) {
        guard !trimmedQuery.isEmpty,
              let target = QuickWorkspaceSwitcherQuickSectionsPolicy.firstSearchMatch(in: flatRows) else {
            return
        }
        selectSessionAndDismiss(workspaceJid: target.workspaceJid, sessionId: target.sessionId)
    }

    private func activeQuickRow(
        _ entry: QuickWorkspaceSwitcherQuickSectionsPolicy.ActiveEntry
    ) -> some View {
        let statusText = entry.status == .pending ? "待处理" : "运行中"
        let statusTint = entry.status == .pending ? palette.warning : palette.textSecondary
        return Button {
            selectSessionAndDismiss(workspaceJid: entry.workspace.jid, sessionId: entry.session.id)
        } label: {
            HStack(spacing: 10) {
                QuickSwitcherStatusDot(
                    status: entry.status,
                    palette: palette,
                    reduceMotion: reduceMotion
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.session.name)
                        .hcFont(.section, weight: entry.isCurrent ? .semibold : .medium)
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Text(entry.workspace.name)
                            .hcFont(.micro, weight: .medium)
                            .foregroundStyle(palette.textSecondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(
                                Capsule().fill(
                                    palette.isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.06)
                                )
                            )
                            .lineLimit(1)
                        Text(statusText)
                            .hcFont(.micro, weight: .medium)
                            .foregroundStyle(statusTint)
                        if entry.isPreviousSession {
                            Text("上一会话")
                                .hcFont(.micro, weight: .medium)
                                .foregroundStyle(palette.textSecondary)
                        }
                    }
                }
                Spacer(minLength: 8)
                if entry.isCurrent {
                    Image(systemName: "checkmark")
                        .hcFont(.caption, weight: .semibold)
                        .foregroundStyle(palette.textPrimary)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
        .listRowBackground(entry.isCurrent ? palette.accent.opacity(0.08) : nil)
        .accessibilityLabel("\(entry.session.name)，\(entry.workspace.name)，\(statusText)")
        .accessibilityIdentifier("quick-switcher-active-\(entry.workspace.jid)-\(entry.session.id)")
    }

    private func recentQuickRow(
        _ entry: QuickWorkspaceSwitcherQuickSectionsPolicy.RecentEntry
    ) -> some View {
        return Button {
            selectSessionAndDismiss(workspaceJid: entry.workspace.jid, sessionId: entry.session.id)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: entry.isPreviousSession ? "arrow.uturn.backward.circle.fill" : "clock")
                    .hcFont(.caption, weight: .medium)
                    .foregroundStyle(entry.isPreviousSession ? palette.accent : palette.textMuted)
                    .frame(width: 14, height: 14)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.session.name)
                        .hcFont(.section, weight: .medium)
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                    Text(entry.workspace.name)
                        .hcFont(.micro)
                        .foregroundStyle(palette.textMuted)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if entry.isPreviousSession {
                    Text("上一会话")
                        .hcFont(.micro, weight: .medium)
                        .foregroundStyle(palette.accent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(palette.accent.opacity(0.12)))
                }
            }
            .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
        .accessibilityLabel(
            entry.isPreviousSession
                ? "上一会话，\(entry.session.name)，\(entry.workspace.name)"
                : "\(entry.session.name)，\(entry.workspace.name)"
        )
        .accessibilityIdentifier("quick-switcher-recent-\(entry.workspace.jid)-\(entry.session.id)")
    }

    private func filteredWorkspaces(
        from orderedWorkspaces: [WorkspaceGroup],
        sessionsByWorkspace: [String: [SessionInfo]]
    ) -> [WorkspaceGroup] {
        guard !trimmedQuery.isEmpty else { return orderedWorkspaces }
        return orderedWorkspaces.filter { ws in
            if ws.name.lowercased().contains(trimmedQuery) || ws.folder.lowercased().contains(trimmedQuery) {
                return true
            }
            let sessions = sessionsByWorkspace[ws.jid] ?? []
            return sessions.contains {
                $0.name.lowercased().contains(trimmedQuery)
                    || ($0.lastMessagePreview?.lowercased().contains(trimmedQuery) ?? false)
            }
        }
    }

    private func switcherFlatRowView(
        _ row: QuickWorkspaceSwitcherLayoutPolicy.FlatRow,
        avatars: Set<String>,
        signals: HCSessionQuickSwitchSignals
    ) -> some View {
        let isHeader: Bool = {
            if case .workspaceHeader = row { return true }
            return false
        }()
        let swipeSession: (WorkspaceGroup, SessionInfo)? = {
            if case let .session(ws, sess) = row { return (ws, sess) }
            return nil
        }()
        let isSelectedSession: Bool = {
            if case let .session(ws, sess) = row {
                return scene.selectedWorkspaceJid == ws.jid && scene.selectedSessionId == sess.id
            }
            return false
        }()
        return HStack(spacing: 0) {
            switch row {
            case let .workspaceHeader(ws, isProtectedHome, sessionCount, isExpanded):
                switcherWorkspaceHeaderRow(
                    workspace: ws,
                    showsAgentAvatar: avatars.contains(ws.jid),
                    isProtectedHome: isProtectedHome,
                    sessionCount: sessionCount,
                    isExpanded: isExpanded
                )
            case let .emptyNewSession(ws):
                Button {
                    store.deferredSessionCreationWorkspaceJid = ws.jid
                    dismiss()
                } label: {
                    Label("新建首个会话", systemImage: "plus.bubble")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(palette.accent)
                        .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                        .padding(.leading, QuickWorkspaceSwitcherLayoutPolicy.childSessionLeadingIndent)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            case let .session(ws, sess):
                switcherSessionRow(workspace: ws, session: sess, signals: signals)
                    .padding(.leading, QuickWorkspaceSwitcherLayoutPolicy.childSessionLeadingIndent)
            case let .showMore(ws, remaining):
                Button {
                    withAnimation(HCMotion.resolve(HCMotion.snappy, reduceMotion: reduceMotion)) {
                        store.showMoreSessions(in: ws.jid)
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text("还有 \(remaining) 条会话")
                            .font(.caption.weight(.medium))
                        Spacer()
                        Image(systemName: "chevron.down")
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(palette.textSecondary)
                    .frame(minHeight: 36)
                    .padding(.leading, QuickWorkspaceSwitcherLayoutPolicy.childSessionLeadingIndent)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
            case let .collapse(ws, initialLimit):
                Button {
                    withAnimation(HCMotion.resolve(HCMotion.snappy, reduceMotion: reduceMotion)) {
                        store.collapseSessionsPage(in: ws.jid)
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text("收起至前 \(initialLimit) 条")
                            .font(.caption.weight(.medium))
                        Spacer()
                        Image(systemName: "chevron.up")
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(palette.textSecondary)
                    .frame(minHeight: 36)
                    .padding(.leading, QuickWorkspaceSwitcherLayoutPolicy.childSessionLeadingIndent)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
            }
        }
        .listRowInsets(
            isHeader
                ? EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 10)
                : EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16)
        )
        .listRowBackground(isSelectedSession ? palette.accent.opacity(0.08) : nil)
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            if let (ws, sess) = swipeSession {
                Button {
                    Task { await store.togglePinSession(workspaceJid: ws.jid, session: sess) }
                } label: {
                    Label(
                        sess.isPinned ? "取消置顶" : "置顶",
                        systemImage: sess.isPinned ? "pin.slash.fill" : "pin.fill"
                    )
                }
                .tint(.orange)
            }
        }
    }

    private func matchedSessions(
        in ws: WorkspaceGroup,
        sessionsByWorkspace: [String: [SessionInfo]]
    ) -> [SessionInfo] {
        let sessions = sessionsByWorkspace[ws.jid] ?? []
        guard !trimmedQuery.isEmpty else { return sessions }
        if ws.name.lowercased().contains(trimmedQuery) || ws.folder.lowercased().contains(trimmedQuery) {
            return sessions
        }
        return sessions.filter {
            $0.name.lowercased().contains(trimmedQuery)
                || ($0.lastMessagePreview?.lowercased().contains(trimmedQuery) ?? false)
        }
    }

    private func switcherWorkspaceHeaderRow(
        workspace ws: WorkspaceGroup,
        showsAgentAvatar: Bool,
        isProtectedHome: Bool,
        sessionCount: Int,
        isExpanded: Bool
    ) -> some View {
        let trailingSlotWidth = QuickWorkspaceSwitcherLayoutPolicy.trailingMenuSlotWidth(isProtectedHome: isProtectedHome)
        return HStack(spacing: 0) {
            Button {
                HCHaptics.light()
                withAnimation(HCMotion.resolve(HCMotion.snappy, reduceMotion: reduceMotion)) {
                    scene.toggleWorkspaceExpanded(ws.jid)
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                    WorkspaceSidebarIcon(
                        workspace: ws, showsAgentAvatar: showsAgentAvatar,
                        customIcon: scene.accountSession?.workspaceSidebarPrefs.customIcon(for: ws.jid)
                    )
                    Text(ws.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if ws.isPinned {
                        Image(systemName: "pin.fill")
                            .hcScaledFont(size: 10, weight: .semibold)
                            .foregroundStyle(palette.warning)
                    }
                    Text("\(sessionCount)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .hcNumericTransition()
                    Spacer(minLength: 4)
                }
                .frame(maxWidth: .infinity, minHeight: QuickWorkspaceSwitcherLayoutPolicy.rowMinHeight, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(ws.name)，\(sessionCount) 个会话")
            .accessibilityValue(isExpanded ? "已展开" : "已收起")
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("quick-switcher-ws-\(ws.jid)")

            // Fixed-column `+` button followed by a constant-width `•••` slot (or symmetrical
            // spacer for protected Home) so every row's `+` stays vertically aligned.
            Button {
                HCHaptics.light()
                store.deferredSessionCreationWorkspaceJid = ws.jid
                dismiss()
            } label: {
                Image(systemName: "plus")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(palette.textSecondary)
                    .frame(
                        width: QuickWorkspaceSwitcherLayoutPolicy.trailingButtonWidth,
                        height: QuickWorkspaceSwitcherLayoutPolicy.rowMinHeight
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("在此工作区新建会话")
            .accessibilityIdentifier("quick-switcher-add-\(ws.jid)")

            if isProtectedHome {
                Color.clear
                    .frame(width: trailingSlotWidth, height: QuickWorkspaceSwitcherLayoutPolicy.rowMinHeight)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            } else {
                Menu {
                    Button(
                        ws.isPinned ? "取消置顶工作区" : "置顶工作区",
                        systemImage: ws.isPinned ? "pin.slash" : "pin"
                    ) {
                        Task { await store.togglePinWorkspace(ws) }
                    }
                    Divider()
                    Button("删除工作区", systemImage: "trash", role: .destructive) {
                        workspacePendingDelete = ws
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(palette.textSecondary)
                        .frame(
                            width: trailingSlotWidth,
                            height: QuickWorkspaceSwitcherLayoutPolicy.rowMinHeight
                        )
                        .contentShape(Rectangle())
                }
                .hcQuietMenu()
                .accessibilityLabel("工作区更多操作")
                .accessibilityIdentifier("quick-switcher-more-\(ws.jid)")
            }
        }
        .textCase(nil)
        .contextMenu {
            Button("在此工作区新建会话", systemImage: "plus.bubble") {
                store.deferredSessionCreationWorkspaceJid = ws.jid
                dismiss()
            }
            if !isProtectedHome {
                Button(
                    ws.isPinned ? "取消置顶工作区" : "置顶工作区",
                    systemImage: ws.isPinned ? "pin.slash" : "pin"
                ) {
                    Task { await store.togglePinWorkspace(ws) }
                }
                Divider()
                Button("删除工作区", systemImage: "trash", role: .destructive) {
                    workspacePendingDelete = ws
                }
            }
        }
    }

    private func switcherSessionRow(
        workspace ws: WorkspaceGroup,
        session sess: SessionInfo,
        signals: HCSessionQuickSwitchSignals
    ) -> some View {
        let isSelected = scene.selectedWorkspaceJid == ws.jid && scene.selectedSessionId == sess.id
        let draft = store.draftText(for: ws.jid, sessionId: sess.id)
        let runtimeKey = SessionAddress.runtimeJid(workspaceJid: ws.jid, sessionId: sess.id)
        let isPending = signals.pendingKeys.contains(runtimeKey)
        let isRunning = signals.runningKeys.contains(runtimeKey)
        return Button {
            selectSessionAndDismiss(workspaceJid: ws.jid, sessionId: sess.id)
        } label: {
            HStack(spacing: 8) {
                if sess.isPinned {
                    Image(systemName: "pin.fill")
                        .hcScaledFont(size: 10, weight: .semibold)
                        .foregroundStyle(palette.warning)
                        .hcSymbolBounce(value: sess.isPinned)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(sess.name)
                        .font(.footnote.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                    if let draft {
                        Text("[草稿] \(draft)")
                            .font(.caption2)
                            .foregroundStyle(palette.accent)
                            .lineLimit(1)
                    } else if let preview = sess.lastMessagePreview, !preview.isEmpty {
                        Text(InlineMarkdown.plainPreview(preview))
                            .font(.caption2)
                            .foregroundStyle(palette.textMuted)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if isPending {
                    Circle()
                        .fill(palette.warning)
                        .frame(width: 7, height: 7)
                        .accessibilityLabel("待处理")
                } else if isRunning {
                    Circle()
                        .fill(palette.success)
                        .frame(width: 7, height: 7)
                        .accessibilityLabel("运行中")
                }
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.accent)
                        .accessibilityLabel("当前会话")
                }
            }
            .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
