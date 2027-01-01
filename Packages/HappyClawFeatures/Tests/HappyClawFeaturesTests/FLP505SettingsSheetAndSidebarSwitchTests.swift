import CoreGraphics
import Foundation
import HappyClawCore
import HappyClawKit
import Testing
@testable import HappyClawFeatures

private final class FLP505CredentialStore: CredentialStoring, @unchecked Sendable {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func clear() {}
}

@Suite("FLP-505 · Settings single-column sheet & sidebar cross-workspace / main-session quota fixes")
@MainActor
struct FLP505SettingsSheetAndSidebarSwitchTests {
    private static let fixedNow = Date(timeIntervalSince1970: 1_796_774_400)
    private static var utc: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    @Test("FLP-505A: Sheet-embedded PlatformHubView always uses single-column NavigationStack (never two-column or NavigationSplitView)")
    func settingsSheetAlwaysUsesSingleColumnStack() {
        for width: CGFloat in [0, 390, 466, 620, 639.9, 640, 680, 720, 820, 951, 1366, .nan, -1] {
            for regular in [false, true] {
                let mode = PlatformHubView.effectiveLayoutMode(
                    isEmbeddedInSheet: true,
                    isRegularWidth: regular,
                    containerWidth: width
                )
                #expect(mode == .singleStack, "Embedded Settings Sheet must stay single-column at width \(width), regular=\(regular)")
                #expect(
                    PlatformHubView.resolvedTwoColumnState(
                        isEmbeddedInSheet: true,
                        isRegularWidth: regular,
                        measuredWidth: width
                    ) == false
                )
            }
        }

        // Comfortable readable sheet width stays in the 540–600pt target range.
        #expect(PlatformHubView.sheetReadableMaxContentWidth >= 540)
        #expect(PlatformHubView.sheetReadableMaxContentWidth <= 600)

        // Standalone non-sheet Settings retains regular split view on macOS (`forbidsSplitView: false`)
        // at >= 640pt, while UIKit (`forbidsSplitView: true`) always stays single-column (FLP-502).
        #expect(PlatformHubView.effectiveLayoutMode(isEmbeddedInSheet: false, isRegularWidth: true, containerWidth: 640, forbidsSplitView: false) == .splitView)
        #expect(PlatformHubView.effectiveLayoutMode(isEmbeddedInSheet: false, isRegularWidth: true, containerWidth: 639, forbidsSplitView: false) == .singleStack)
        #expect(PlatformHubView.effectiveLayoutMode(isEmbeddedInSheet: false, isRegularWidth: false, containerWidth: 951, forbidsSplitView: false) == .singleStack)
        #expect(PlatformHubView.effectiveLayoutMode(isEmbeddedInSheet: false, isRegularWidth: true, containerWidth: 951, forbidsSplitView: true) == .singleStack)
    }

    @Test("FLP-505A: Appearance menu uses concise title '外观' while retaining search keywords")
    func appearanceMenuEntryUsesConciseTitleAndRetainsSearchKeywords() {
        let entries = PlatformMenu.entries(in: .personalization)
        let appearance = entries.first { $0.destination == .appearance }
        #expect(appearance?.title == "外观")
        #expect(PlatformMenu.entries(in: .personalization, matching: "外观").map(\.destination) == [.appearance])
        #expect(PlatformMenu.entries(in: .personalization, matching: "液态玻璃").map(\.destination) == [.appearance])
        #expect(PlatformMenu.entries(in: .personalization, matching: "字体").map(\.destination) == [.appearance])
        #expect(PlatformMenu.entries(in: .personalization, matching: "实时").map(\.destination) == [.appearance])
        #expect(PlatformMenu.entries(in: .personalization, matching: "画廊").map(\.destination) == [.appearance])
        #expect(PlatformMenu.entries(in: .personalization, matching: "预览").map(\.destination) == [.appearance])
    }

    @Test("FLP-505B1: Recent feed defaults to all-workspaces mixed mode, clears legacy single-workspace lock, and supports 1-tap reset")
    func recentFeedDefaultsCrossWorkspaceAndClearsLegacyLock() throws {
        let suite = "io.happyclaw.tests.flp505-recent-scope.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppStore(
            keychain: FLP505CredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false
        )
        let iso = ISO8601DateFormatter()
        func ts(_ minutesAgo: Double) -> String {
            iso.string(from: Self.fixedNow.addingTimeInterval(-minutesAgo * 60))
        }

        let wsMovies = WorkspaceGroup(jid: "web:movies", name: "AI 选片", folder: "movies")
        let wsApple = WorkspaceGroup(jid: "web:apple", name: "happyclaw-apple", folder: "happyclaw-apple")
        let wsHome = WorkspaceGroup(jid: "web:home", name: "flipped Home", folder: "home", isHome: true)
        store.workspaces = [wsMovies, wsApple, wsHome]
        store.sessionsByWorkspace = [
            wsMovies.jid: [SessionInfo(id: "s-m", name: "选片主对话", createdAt: ts(30), lastActiveAt: ts(10))],
            wsApple.jid: [SessionInfo(id: "s-a", name: "苹果端研发", createdAt: ts(20), lastActiveAt: ts(2))],
            wsHome.jid: [SessionInfo(id: "s-h", name: "日常助手", createdAt: ts(15), lastActiveAt: ts(5))],
        ]

        // Simulate a legacy persisted single-workspace lock from before FLP-505.
        let legacyKey = "hc.sessions.lastScope.\(store.sharedData.identityNamespace)"
        defaults.set(wsMovies.jid, forKey: legacyKey)

        let model = SessionFeedModel(store: store, promotePinned: false, userDefaults: defaults)
        model.start()
        model.sync(now: Self.fixedNow, calendar: Self.utc)

        #expect(model.scope == .all)
        #expect(!model.isWorkspaceFiltered)
        #expect(model.activeWorkspaceFilterName == nil)
        #expect(model.showsWorkspaceTag)
        #expect(defaults.string(forKey: legacyKey) == nil, "Legacy single-workspace lock must be cleared on startup")

        let mixedRows = model.renderedSections.flatMap { section in
            section.entries.compactMap { entry -> SessionRowViewState? in
                if case let .row(state) = entry { return state }
                return nil
            }
        }
        // All 3 workspaces are mixed in descending recent-activity order with workspace tags.
        #expect(mixedRows.map(\.sessionId) == ["s-a", "s-h", "s-m"])
        #expect(mixedRows.map(\.workspaceTag) == ["happyclaw-apple", "flipped Home", "AI 选片"])

        // Explicit workspace filter narrows the list; 1-tap clearWorkspaceFilter restores all workspaces.
        model.setScope(.workspace(wsMovies.jid))
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        #expect(model.isWorkspaceFiltered)
        #expect(model.activeWorkspaceFilterName == "AI 选片")
        let filteredIds = model.renderedSections.flatMap { section in
            section.entries.compactMap { entry -> String? in
                if case let .row(state) = entry { return state.sessionId }
                return nil
            }
        }
        #expect(filteredIds == ["s-m"])

        model.clearWorkspaceFilter()
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        #expect(model.scope == .all)
        #expect(!model.isWorkspaceFiltered)
        let restoredIds = model.renderedSections.flatMap { section in
            section.entries.compactMap { entry -> String? in
                if case let .row(state) = entry { return state.sessionId }
                return nil
            }
        }
        #expect(restoredIds == ["s-a", "s-h", "s-m"])
    }

    @Test("FLP-505B2: Expanded workspace allocates visibleSessionLimit strictly to user/main sessions and places background tasks after them")
    func expandedWorkspaceKeepsMainSessionsFirstAndNeverLetsSubtasksConsumeQuota() {
        let ws = WorkspaceGroup(jid: "web:apple", name: "happyclaw-apple", folder: "happyclaw-apple")
        // 5 recent background/automated subtasks at the very front of the server payload,
        // followed by 8 user normal/main conversations and 170 unloaded server sessions.
        let backgroundTasks: [SessionInfo] = [
            SessionInfo(id: "bg-1", name: "自动任务 1", status: "running", createdAt: "2027-01-01T10:05:00Z", sourceKind: "work_item"),
            SessionInfo(id: "bg-2", name: "自动任务 2", status: "running", createdAt: "2027-01-01T10:04:00Z", sourceKind: "automation"),
            SessionInfo(id: "bg-3", name: "自动任务 3", status: "idle", createdAt: "2027-01-01T10:03:00Z", sourceKind: "work_item", automationId: "cron-1"),
            SessionInfo(id: "bg-4", name: "子代理 4", kind: "spawn", status: "idle", createdAt: "2027-01-01T10:02:00Z"),
            SessionInfo(id: "bg-5", name: "自动任务 5", status: "idle", createdAt: "2027-01-01T10:01:00Z", sourceKind: "work_item"),
        ]
        let mainConversations: [SessionInfo] = (1...8).map { i in
            SessionInfo(
                id: "main-\(i)",
                name: i == 1 ? "主会话" : "普通对话 \(i)",
                createdAt: "2027-01-01T09:0\(9 - i):00Z"
            )
        }

        let rows = HCWorkspaceDirectoryLayout.rows(
            workspaces: [ws],
            sessionsByWorkspace: [ws.jid: backgroundTasks + mainConversations],
            trimmedQuery: "",
            isLoadingSessions: false,
            isWorkspaceExpanded: { _ in true },
            visibleSessionLimit: { _ in 6 },
            initialSessionsPerWorkspace: 6,
            unloadedSessionCount: { _ in 170 },
            foldsIdleWhenCollapsed: true,
            groupWorkItems: true
        )

        // Expected order:
        // 0: workspaceHeader
        // 1..6: main-1 ... main-6 (full 6-slot quota allocated to ordinary/main conversations!)
        // 7: workItemGroupHeader (collapsed "后台任务 5", AFTER ordinary sessions)
        // 8: showMore (remaining = 2 hidden ordinary + 170 unloaded = 172)
        #expect(rows.count == 9)
        if case .workspaceHeader = rows[0].kind {} else { Issue.record("Row 0 must be workspace header") }

        let leadingSessionIds = rows[1...6].compactMap { row -> String? in
            if case let .session(_, session) = row.kind { return session.id }
            return nil
        }
        #expect(leadingSessionIds == ["main-1", "main-2", "main-3", "main-4", "main-5", "main-6"])

        if case let .workItemGroupHeader(_, totalCount, runningCount, _, _, isExpanded, _) = rows[7].kind {
            #expect(totalCount == 5)
            #expect(runningCount == 2)
            #expect(!isExpanded, "Background task group must stay collapsed by default after main sessions")
        } else {
            Issue.record("Row 7 must be trailing background-task group header")
        }

        if case let .showMore(_, remaining) = rows[8].kind {
            #expect(remaining == 172)
        } else {
            Issue.record("Row 8 must be showMore for remaining hidden ordinary + unloaded sessions")
        }
    }

    @Test("FLP-505B2: Collapsed workspace keeps unread/attention automation sessions individually visible before running background fold")
    func collapsedWorkspacePreservesUnreadAutomationVisibility() {
        let ws = WorkspaceGroup(jid: "web:apple", name: "happyclaw-apple", folder: "happyclaw-apple")
        let unreadAuto = SessionInfo(id: "auto-unread", name: "夜间巡检结果", status: "idle", createdAt: "2027-01-01T10:05:00Z", sourceKind: "automation")
        let runningWorker = SessionInfo(id: "bg-run", name: "后台构建", status: "running", createdAt: "2027-01-01T10:04:00Z", sourceKind: "work_item")
        let idleMain = SessionInfo(id: "main-1", name: "主会话", status: "idle", createdAt: "2027-01-01T09:00:00Z")

        let rows = HCWorkspaceDirectoryLayout.rows(
            workspaces: [ws],
            sessionsByWorkspace: [ws.jid: [unreadAuto, runningWorker, idleMain]],
            trimmedQuery: "",
            isLoadingSessions: false,
            isWorkspaceExpanded: { _ in false },
            visibleSessionLimit: { _ in 6 },
            initialSessionsPerWorkspace: 6,
            foldsIdleWhenCollapsed: true,
            isRunning: { _, s in s.id == "bg-run" },
            keepsVisibleWhenFolded: { _, s in s.id == "auto-unread" || s.id == "bg-run" },
            groupWorkItems: true
        )

        // Row 0: workspaceHeader
        // Row 1: auto-unread kept individually visible (not hidden behind running-only background fold)
        // Row 2: workItemGroupHeader for runningWorker (1 running)
        // Row 3: idleFold for idleMain
        #expect(rows.count == 4)
        if case let .session(_, s) = rows[1].kind {
            #expect(s.id == "auto-unread")
        } else {
            Issue.record("Row 1 must keep unread automation individually visible when collapsed")
        }
        if case let .workItemGroupHeader(_, total, running, _, _, _, _) = rows[2].kind {
            #expect(total == 1 && running == 1)
        } else {
            Issue.record("Row 2 must fold running background task into trailing group header")
        }
        if case let .idleFold(_, count, _) = rows[3].kind {
            #expect(count == 1)
        } else {
            Issue.record("Row 3 must be idleFold for remaining idle session")
        }
    }
}
