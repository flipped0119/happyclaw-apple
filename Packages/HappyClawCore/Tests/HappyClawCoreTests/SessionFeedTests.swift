import Foundation
import Testing
import HappyClawKit
@testable import HappyClawCore

/// In-memory server: each workspace's full list in server order, paged like `/agents?limit&offset`.
@MainActor
private final class FakeFeedServer {
    let workspaces: [WorkspaceGroup]
    let full: [String: [SessionInfo]]
    var loaded: [String: [SessionInfo]] = [:]
    var states: [String: SessionPageState] = [:]
    var requests: [(jid: String, offset: Int)] = []
    /// Fail requests for this workspace at or past this offset.
    var failFromOffset: [String: Int] = [:]
    /// Answer `.loaded` without merging anything (a server stuck on `hasMore`).
    var stall = false

    init(_ lists: [(WorkspaceGroup, [SessionInfo])]) {
        workspaces = lists.map(\.0)
        var full: [String: [SessionInfo]] = [:]
        for (workspace, sessions) in lists { full[workspace.jid] = SessionOrdering.sort(sessions) }
        self.full = full
        // First screen: the bundled first page of every workspace.
        for workspace in workspaces { apply(workspace.jid, offset: 0) }
    }

    func snapshot(_ scope: SessionFeed.Scope = .all, promotePinned: Bool = true) -> SessionFeed.Snapshot {
        SessionFeed.snapshot(workspaces: workspaces, sessions: loaded, states: states, scope: scope,
                             promotePinned: promotePinned)
    }

    func loadPage(_ jid: String) -> SessionPageLoadOutcome {
        guard states[jid]?.hasMore == true else { return .skipped }
        let offset = SessionListPaging.nextOffset(loadedCount: loaded[jid]?.count ?? 0)
        requests.append((jid, offset))
        if let failAt = failFromOffset[jid], offset >= failAt { return .failed("加载更多会话失败：offline") }
        if stall { return .loaded }
        apply(jid, offset: offset)
        return .loaded
    }

    private func apply(_ jid: String, offset: Int) {
        let all = full[jid] ?? []
        let limit = SessionListPaging.pageSize
        let slice = Array(all.dropFirst(offset).prefix(limit))
        let page = HappyClawAPIClient.SessionsPage(sessions: slice, total: all.count,
                                                   hasMore: offset + slice.count < all.count)
        let window = SessionListPaging.interpret(page, limit: limit, offset: offset)
        loaded[jid] = SessionListPaging.merge(loaded[jid] ?? [], window.sessions)
        states[jid] = window.state
    }

    func fill(_ wanted: Int, scope: SessionFeed.Scope = .all) async -> SessionFeedLoadState {
        await SessionFeed.fill(wanted: wanted, snapshot: { self.snapshot(scope) }, loadPage: { self.loadPage($0) })
    }
}

@Suite("SessionFeed")
@MainActor
struct SessionFeedTests {
    private static let base = ISO8601DateFormatter().date(from: "2026-12-08T12:00:00Z") ?? Date()

    private static func stamp(minutesAgo: Int) -> String {
        ISO8601DateFormatter().string(from: base.addingTimeInterval(TimeInterval(-60 * minutesAgo)))
    }

    private static func session(
        _ id: String, minutesAgo: Int, source: String? = nil, kind: String = "conversation",
        pinned: Bool = false, status: String = "idle"
    ) -> SessionInfo {
        let time = stamp(minutesAgo: minutesAgo)
        return SessionInfo(id: id, name: id, kind: kind, status: status, createdAt: time, lastActiveAt: time,
                           pinnedAt: pinned ? time : nil, sourceKind: source)
    }

    private static func workspace(_ jid: String, home: Bool = false) -> WorkspaceGroup {
        WorkspaceGroup(jid: jid, name: jid, folder: jid, isHome: home)
    }

    /// One 220-session workspace whose newest 100 rows are almost all work-item workers
    /// (rows 50–99 are only work items, so that page adds nothing visible), plus three small ones
    /// that are older than every row of the big one.
    private static func fixture() -> [(WorkspaceGroup, [SessionInfo])] {
        var big: [SessionInfo] = []
        for index in 0..<220 {
            let source: String?
            switch index {
            case 0..<5: source = nil
            case 5..<100: source = "work_item"
            case 100..<200: source = "automation"
            default: source = nil
            }
            big.append(session("big-\(index)", minutesAgo: index, source: source))
        }
        let small = (1...3).map { number in
            (workspace("web:small-\(number)"),
             (0..<10).map { session("s\(number)-\($0)", minutesAgo: 1_000 + number * 10 + $0) })
        }
        return [(workspace("web:big"), big)] + small
    }

    /// Listed rows of the fully loaded fixture in feed order, from an independent sort.
    private static func expectedOrder(_ lists: [(WorkspaceGroup, [SessionInfo])]) -> [String] {
        let order = SessionOrdering.Order()
        let rows = lists.flatMap { workspace, sessions in
            sessions.map { (workspace.jid, $0) }
        }
        return rows.sorted { lhs, rhs in
            let lt = order.time(of: lhs.1), rt = order.time(of: rhs.1)
            if lhs.1.isPinned != rhs.1.isPinned { return lhs.1.isPinned }
            if lt != rt { return lt > rt }
            return "\(lhs.0)::\(lhs.1.id)" < "\(rhs.0)::\(rhs.1.id)"
        }.map { "\($0.0)::\($0.1.id)" }
    }

    @Test("The first screen shows a screenful of lines even when the newest pages are hidden or folded")
    func firstScreen() async {
        let server = FakeFeedServer(Self.fixture())
        let initial = server.snapshot()
        // The first page lists 5 conversations and 45 workers; only the conversations count as
        // lines, and the small workspaces are held back by the frontier.
        #expect(initial.rows.count == 50)
        #expect(initial.rows.count(where: { $0.session.sourceKind == "work_item" }) == 45)
        #expect(initial.lineCount == 5)
        #expect(initial.heldBackCount == 30)
        #expect(initial.nextPageWorkspaceJid == "web:big")

        let state = await server.fill(25)
        let after = server.snapshot()
        #expect(state == .idle)
        // 25 lines: the page at offset 48 added only workers and the next ones mostly folded
        // automation runs; neither stopped the loop.
        #expect(after.lineCount >= 25)
        #expect(server.requests.first?.offset == 48)
        #expect(server.requests.count >= 3)
        #expect(after.rows.count(where: { $0.session.sourceKind == "work_item" }) == 95)
        let screen = SessionFeed.prefix(after.rows, lines: 25)
        #expect(screen.count(where: \.countsTowardScreenful) == 25)
        #expect(screen.count(where: { !$0.takesOwnLine }) == 100)
    }

    @Test("Repeated requests for more reach exhausted in server order without duplicates")
    func reachesExhausted() async {
        let lists = Self.fixture()
        let server = FakeFeedServer(lists)
        var wanted = 25
        var state = SessionFeedLoadState.idle
        for _ in 0..<40 where state != .exhausted {
            state = await server.fill(wanted)
            #expect(state != .loading)
            if case .failed = state { break }
            wanted += 25
        }
        let final = server.snapshot()
        let ids = final.rows.map(\.id)
        #expect(state == .exhausted)
        #expect(final.isComplete)
        #expect(Set(ids).count == ids.count)
        #expect(ids == Self.expectedOrder(lists))
        #expect(ids.count == 250)
        // Each workspace's rows keep the server order.
        for (workspace, sessions) in lists {
            let mine = final.rows.filter { $0.workspaceJid == workspace.jid }.map(\.session.id)
            let server = SessionOrdering.sort(sessions).map(\.id)
            #expect(mine == server)
        }
    }

    @Test("Work-item workers are listed but are neither conversations nor screenful lines")
    func workItemsListedNotConversations() async {
        let lists = Self.fixture()
        let server = FakeFeedServer(lists)
        for _ in 0..<10 { _ = await server.fill(1_000) }
        let snapshot = server.snapshot()
        let counts = snapshot.counts
        #expect(counts.workItems == 95)
        #expect(counts.automationRuns == 100)
        #expect(counts.conversations == 55)
        // "仅搜索已加载的 N 个对话" counts conversations, runs and spawns, not workers.
        #expect(counts.listed == 155)
        #expect(!counts.hasUnloaded)
        // 55 conversations and the pinned-less automation runs never count; workers do not either.
        #expect(snapshot.lineCount == 55)
        // "共 N 个对话" counts conversations only: no automation runs, spawns or work items.
        #expect(SessionFeedVisibility.conversationCount(lists[0].1) == 25)
        let spawn = Self.session("spawn", minutesAgo: 0, kind: "spawn")
        #expect(!SessionFeedVisibility.isConversation(spawn))
        let withSpawn = SessionFeed.snapshot(workspaces: [Self.workspace("web:s")],
                                             sessions: ["web:s": [spawn, Self.session("c", minutesAgo: 1)]],
                                             states: [:], scope: .all)
        #expect(withSpawn.counts.conversations == 1)
        #expect(withSpawn.counts.spawns == 1)
        #expect(withSpawn.counts.listed == 2)
        let worker = lists[0].1[10]
        #expect(SessionFeedVisibility.isWorkItem(worker))
        #expect(SessionFeedVisibility.takesOwnLine(worker))
        #expect(!SessionFeedVisibility.countsTowardScreenful(worker))
        #expect(!SessionFeedVisibility.isConversation(worker))
    }

    @Test("A failed page reports failure and a retry continues where it stopped")
    func failureAndRetry() async {
        let server = FakeFeedServer(Self.fixture())
        server.failFromOffset["web:big"] = 96
        let failed = await server.fill(25)
        #expect(failed == .failed("加载更多会话失败：offline"))
        let loadedBefore = server.loaded["web:big"]?.count

        server.failFromOffset = [:]
        let retried = await server.fill(25)
        #expect(retried == .idle)
        #expect(server.snapshot().lineCount >= 25)
        #expect((server.loaded["web:big"]?.count ?? 0) > (loadedBefore ?? 0))
        let ids = server.loaded["web:big"]?.map(\.id) ?? []
        #expect(Set(ids).count == ids.count)
    }

    @Test("A page that changes nothing stops instead of spinning")
    func stalledPage() async {
        let server = FakeFeedServer(Self.fixture())
        server.stall = true
        let state = await server.fill(25)
        #expect(state == .failed("服务器没有返回更多会话"))
        #expect(server.requests.count == 1)
    }

    @Test("A fill stops after the page budget and can be asked again")
    func pageBudget() async {
        let server = FakeFeedServer(Self.fixture())
        let state = await SessionFeed.fill(wanted: 1_000, maxPages: 1,
                                           snapshot: { server.snapshot() }, loadPage: { server.loadPage($0) })
        #expect(state == .idle)
        #expect(server.requests.count == 1)
    }

    @Test("Mixed timestamp formats order by instant, like SessionOrdering")
    func mixedTimestamps() {
        // 10:00:00.123Z is later than 17:30+08:00 (09:30Z), though it sorts earlier as a string.
        let utc = SessionInfo(id: "utc", name: "utc", createdAt: "2026-12-08T10:00:00.123Z",
                              lastActiveAt: "2026-12-08T10:00:00.123Z")
        let offset = SessionInfo(id: "cn", name: "cn", createdAt: "2026-12-08T17:30:00+08:00",
                                 lastActiveAt: "2026-12-08T17:30:00+08:00")
        let plain = SessionInfo(id: "plain", name: "plain", createdAt: "2026-12-08T09:45:00Z",
                                lastActiveAt: "2026-12-08T09:45:00Z")
        let a = Self.workspace("web:a"), b = Self.workspace("web:b"), c = Self.workspace("web:c")
        let snapshot = SessionFeed.snapshot(
            workspaces: [a, b, c], sessions: ["web:a": [utc], "web:b": [offset], "web:c": [plain]],
            states: [:], scope: .all
        )
        #expect(snapshot.rows.map(\.session.id) == ["utc", "plain", "cn"])
        #expect(SessionOrdering.sort([offset, plain, utc]).map(\.id) == ["utc", "plain", "cn"])
        #expect(UnifiedFeedOrdering.precedes(lhsWorkspace: a, lhsSession: utc, lhsId: "a",
                                             rhsWorkspace: b, rhsSession: offset, rhsId: "b"))
        #expect(UnifiedFeedOrdering.precedes(lhsWorkspace: c, lhsSession: plain, lhsId: "c",
                                             rhsWorkspace: b, rhsSession: offset, rhsId: "b"))
        #expect(SessionFeed.precedes(.init(workspace: a, session: utc), .init(workspace: b, session: offset)))
    }

    @Test("Sorting the unified feed with one parser matches the pairwise comparator")
    func unifiedFeedSorted() {
        struct Item { let workspace: WorkspaceGroup; let session: SessionInfo; let id: String }
        let home = Self.workspace("web:home", home: true), a = Self.workspace("web:a")
        func row(_ ws: WorkspaceGroup, _ id: String, _ time: String, kind: String = "conversation", pinned: Bool = false) -> Item {
            Item(workspace: ws, session: SessionInfo(id: id, name: id, kind: kind, createdAt: time, lastActiveAt: time,
                                                     pinnedAt: pinned ? time : nil), id: "\(ws.jid)#\(id)")
        }
        let items = [
            row(a, "cn", "2026-12-08T17:30:00+08:00"),
            row(a, "utc", "2026-12-08T10:00:00.123Z"),
            row(home, "plain", "2026-12-08T09:45:00Z"),
            row(a, "tie", "2026-12-08T09:45:00Z"),
            row(home, "spawn", "2026-12-08T11:00:00Z", kind: "spawn"),
            row(a, "pin", "2026-12-01T00:00:00Z", pinned: true),
            row(home, "bad", "not a date"),
        ]
        let sorted = UnifiedFeedOrdering.sorted(items, workspace: \.workspace, session: \.session, id: \.id)
        #expect(sorted.map(\.session.id) == ["pin", "utc", "plain", "tie", "cn", "bad", "spawn"])
        let order = SessionOrdering.Order()
        let pairwise = items.sorted {
            UnifiedFeedOrdering.precedes(lhsWorkspace: $0.workspace, lhsSession: $0.session, lhsId: $0.id,
                                         rhsWorkspace: $1.workspace, rhsSession: $1.session, rhsId: $1.id, order: order)
        }
        #expect(sorted.map(\.id) == pairwise.map(\.id))
    }

    @Test("Pinned rows lead the feed by activity; an activity-only feed interleaves them")
    func pinnedOrdering() {
        let a = Self.workspace("web:a"), b = Self.workspace("web:b")
        let oldPinned = Self.session("old-pin", minutesAgo: 500, pinned: true)
        let newPinned = Self.session("new-pin", minutesAgo: 300, pinned: true)
        let fresh = Self.session("fresh", minutesAgo: 1)
        let spawn = Self.session("spawn", minutesAgo: 0, kind: "spawn")
        let sessions = ["web:a": [oldPinned, fresh], "web:b": [newPinned, spawn]]

        let promoted = SessionFeed.snapshot(workspaces: [a, b], sessions: sessions, states: [:], scope: .all)
        #expect(promoted.rows.map(\.session.id) == ["new-pin", "old-pin", "fresh", "spawn"])

        let activity = SessionFeed.snapshot(workspaces: [a, b], sessions: sessions, states: [:], scope: .all,
                                            promotePinned: false)
        #expect(activity.rows.map(\.session.id) == ["fresh", "new-pin", "old-pin", "spawn"])

        let pinned = SessionFeed.snapshot(workspaces: [a, b], sessions: sessions, states: [:], scope: .pinned)
        #expect(pinned.rows.map(\.session.id) == ["new-pin", "old-pin"])

        let one = SessionFeed.snapshot(workspaces: [a, b], sessions: sessions, states: [:], scope: .workspace("web:a"))
        #expect(one.rows.map(\.session.id) == ["old-pin", "fresh"])
    }

    @Test("A workspace with unloaded pages holds back rows it could still precede")
    func frontierHoldsBack() {
        let a = Self.workspace("web:a"), b = Self.workspace("web:b")
        let sessions = [
            "web:a": [Self.session("a0", minutesAgo: 0), Self.session("a1", minutesAgo: 10)],
            "web:b": [Self.session("b0", minutesAgo: 5), Self.session("b1", minutesAgo: 20)],
        ]
        let states = ["web:a": SessionPageState(total: 9, hasMore: true)]
        let snapshot = SessionFeed.snapshot(workspaces: [a, b], sessions: sessions, states: states, scope: .all)
        #expect(snapshot.rows.map(\.session.id) == ["a0", "b0", "a1"])
        #expect(snapshot.heldBackCount == 1)
        #expect(snapshot.nextPageWorkspaceJid == "web:a")
        #expect(snapshot.counts.hasUnloaded)
        #expect(SessionFeed.nextStep(snapshot, wanted: 3) == .satisfied)
        #expect(SessionFeed.nextStep(snapshot, wanted: 4) == .fetch("web:a"))

        // Pinned scope: a workspace whose loaded rows already passed its pins cannot add more.
        let pinnedStates = ["web:b": SessionPageState(total: 9, hasMore: true)]
        let pinned = SessionFeed.snapshot(workspaces: [a, b], sessions: sessions, states: pinnedStates, scope: .pinned)
        #expect(pinned.isComplete)
        #expect(SessionFeed.nextStep(pinned, wanted: 25) == .exhausted)

        // Searching shows every loaded match.
        let search = SessionFeed.snapshot(workspaces: [a, b], sessions: sessions, states: states, scope: .all,
                                          query: "1")
        #expect(search.rows.map(\.session.id) == ["a1", "b1"])
    }

    @Test("Automation runs fold into one line at the end of each time section")
    func grouping() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        let a = Self.workspace("web:a"), b = Self.workspace("web:b")
        let rows: [SessionFeed.Row] = [
            .init(workspace: a, session: Self.session("pin", minutesAgo: 3_000, pinned: true)),
            .init(workspace: a, session: Self.session("run1", minutesAgo: 1, source: "automation", status: "running")),
            .init(workspace: b, session: Self.session("chat", minutesAgo: 2, status: "error")),
            .init(workspace: a, session: Self.session("run2", minutesAgo: 3, source: "automation", status: "error")),
            .init(workspace: b, session: Self.session("run3", minutesAgo: 4, source: "automation")),
            .init(workspace: a, session: Self.session("yday", minutesAgo: 60 * 13)),
            .init(workspace: b, session: Self.session("lone", minutesAgo: 60 * 14, source: "automation")),
            .init(workspace: a, session: Self.session("old", minutesAgo: 60 * 24 * 30)),
        ]
        let now = Self.base
        let sections = SessionFeedGrouping.sections(rows, now: now, calendar: calendar, pinnedSection: true)
        #expect(sections.map(\.bucket) == [.pinned, .today, .yesterday, .earlier])
        // One group per section, across workspaces, after the section's conversations.
        let today = sections[1].entries
        #expect(today.map(\.id) == ["web:b::chat", SessionFeedGrouping.AutomationGroup.id(for: .today)])
        guard case .automationGroup(let group, let expanded) = today[1] else {
            Issue.record("expected a folded group")
            return
        }
        #expect(!expanded)
        #expect(group.rows.map(\.session.id) == ["run1", "run2", "run3"])
        #expect(group.count == 3)
        #expect(group.failedCount == 1)
        #expect(group.runningCount == 1)
        #expect(group.latest?.session.id == "run1")
        // A single run still folds.
        #expect(sections[2].entries.map(\.id) == ["web:a::yday", "automation::\(SessionFeedGrouping.Bucket.yesterday.rawValue)"])

        let open = SessionFeedGrouping.sections(rows, now: now, calendar: calendar, pinnedSection: false,
                                                expandedGroupIds: [group.id])
        // Without a pinned section the pin falls into its own time section (two days ago).
        #expect(open.map(\.bucket) == [.today, .yesterday, .lastSevenDays, .earlier])
        #expect(open[0].entries.map(\.id)
            == ["web:b::chat", group.id, "web:a::run1", "web:a::run2", "web:b::run3"])
        #expect(open[2].entries.map(\.id) == ["web:a::pin"])
    }

    @Test("Rows carry the workspace name and the server status")
    func rowFields() {
        let ws = WorkspaceGroup(jid: "web:ops", name: "运维", folder: "ops")
        let running = SessionFeed.Row(workspace: ws, session: Self.session("r", minutesAgo: 0, status: "running"))
        let failed = SessionFeed.Row(workspace: ws, session: Self.session("e", minutesAgo: 0, status: "error"))
        let idle = SessionFeed.Row(workspace: ws, session: Self.session("i", minutesAgo: 0))
        #expect(running.workspaceName == "运维")
        #expect(running.serverStatus == .running)
        #expect(failed.serverStatus == .error)
        #expect(idle.serverStatus == nil)
    }

    @Test("A screen of lines keeps folded runs until the next line")
    func prefixByLines() {
        let ws = Self.workspace("web:a")
        let rows: [SessionFeed.Row] = [
            .init(workspace: ws, session: Self.session("c0", minutesAgo: 0)),
            .init(workspace: ws, session: Self.session("r0", minutesAgo: 1, source: "automation")),
            .init(workspace: ws, session: Self.session("c1", minutesAgo: 2)),
            .init(workspace: ws, session: Self.session("r1", minutesAgo: 3, source: "automation")),
            .init(workspace: ws, session: Self.session("r2", minutesAgo: 4, source: "automation", pinned: true)),
            .init(workspace: ws, session: Self.session("c2", minutesAgo: 5)),
        ]
        #expect(SessionFeed.prefix(rows, lines: 0).isEmpty)
        #expect(SessionFeed.prefix(rows, lines: 1).map(\.session.id) == ["c0", "r0"])
        #expect(SessionFeed.prefix(rows, lines: 2).map(\.session.id) == ["c0", "r0", "c1", "r1"])
        // A pinned run takes its own line.
        #expect(SessionFeed.prefix(rows, lines: 3).map(\.session.id) == ["c0", "r0", "c1", "r1", "r2"])
        #expect(SessionFeed.prefix(rows, lines: 9).count == 6)
    }

    @Test("Snapshot records eligible parent IDs held back behind the paging frontier only when workers exist")
    func snapshotTracksHeldBackParentIDs() {
        let a = Self.workspace("web:a"), b = Self.workspace("web:b")
        let states = ["web:b": SessionPageState(total: 5, hasMore: true)]

        let withoutWorkers = SessionFeed.snapshot(
            workspaces: [a, b],
            sessions: [
                "web:a": [Self.session("p-old", minutesAgo: 20)],
                "web:b": [Self.session("b0", minutesAgo: 5)],
            ],
            states: states,
            scope: .all
        )
        #expect(withoutWorkers.heldBackCount == 1)
        #expect(withoutWorkers.heldBackParentIDs.isEmpty)

        let withWorkers = SessionFeed.snapshot(
            workspaces: [a, b],
            sessions: [
                "web:a": [
                    Self.session("w0", minutesAgo: 1, source: "work_item"),
                    Self.session("p-old", minutesAgo: 20),
                    Self.session("auto-old", minutesAgo: 21, source: "automation"),
                    Self.session("w-old", minutesAgo: 22, source: "work_item"),
                ],
                "web:b": [Self.session("b0", minutesAgo: 5)],
            ],
            states: states,
            scope: .all
        )
        #expect(withWorkers.rows.map(\.session.id) == ["w0", "b0"])
        #expect(withWorkers.heldBackParentIDs == ["web:a::p-old"])
    }
}
