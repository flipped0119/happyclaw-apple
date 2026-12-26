import Foundation
import Testing
import HappyClawKit
@testable import HappyClawCore

@Suite("SessionListPaging")
struct SessionListPagingTests {
    private func session(_ id: String, active: String, pinnedAt: String? = nil) -> SessionInfo {
        SessionInfo(
            id: id,
            name: id,
            status: "idle",
            createdAt: "2026-01-01T00:00:00Z",
            lastActiveAt: active,
            pinnedAt: pinnedAt,
            lastMessagePreview: nil
        )
    }

    private func page(_ ids: [String], total: Int, hasMore: Bool, nextCursor: String? = nil) -> HappyClawAPIClient.SessionsPage {
        HappyClawAPIClient.SessionsPage(
            sessions: ids.map { session($0, active: "2026-06-01T00:00:00Z") },
            total: total,
            hasMore: hasMore,
            nextCursor: nextCursor
        )
    }

    @Test("A partial page keeps paging state with the server total and nextCursor")
    func partialPage() {
        let window = SessionListPaging.interpret(page(["a", "b"], total: 10, hasMore: true, nextCursor: "cur-2"), limit: 2, offset: 0)
        #expect(window.sessions.map(\.id) == ["a", "b"])
        #expect(window.state == SessionPageState(total: 10, hasMore: true, nextCursor: "cur-2"))
    }

    @Test("A bundled first page keeps paging state and nextCursor; complete or metadata-free bundles do not")
    func bundledPage() {
        let rows = ["a", "b"].map { session($0, active: "2026-06-01T00:00:00Z") }
        typealias Page = HappyClawAPIClient.BundledSessionPage
        #expect(SessionListPaging.interpretBundled(sessions: rows, page: Page(total: 9, limit: 2, hasMore: true, nextCursor: "cur-b"))
            == SessionPageState(total: 9, hasMore: true, nextCursor: "cur-b"))
        // A bad total still reports at least one more row.
        #expect(SessionListPaging.interpretBundled(sessions: rows, page: Page(total: 1, limit: 2, hasMore: true))
            == SessionPageState(total: 3, hasMore: true))
        #expect(SessionListPaging.interpretBundled(sessions: rows, page: Page(total: 2, limit: 2, hasMore: false, nextCursor: "ignored")) == nil)
        // No metadata: an older server bundled the complete list.
        #expect(SessionListPaging.interpretBundled(sessions: rows, page: nil) == nil)
        // More rows than the reported limit: the limit was not applied, so the list is complete.
        #expect(SessionListPaging.interpretBundled(sessions: rows, page: Page(total: 9, limit: 1, hasMore: true, nextCursor: "ignored")) == nil)
    }

    @Test("The last page completes the list")
    func lastPage() {
        let window = SessionListPaging.interpret(page(["a"], total: 3, hasMore: false), limit: 2, offset: 2)
        #expect(window.state == nil)
    }

    @Test("An old server that ignores limit returns the complete list")
    func oldServerIgnoresLimit() {
        // Old servers answer with every row and no paging fields (hasMore defaults to false).
        let full = SessionListPaging.interpret(page(["a", "b", "c"], total: 3, hasMore: false), limit: 2, offset: 0)
        #expect(full.state == nil)
        // Even if a proxy claims more, more rows than requested means the limit was ignored.
        let overfull = SessionListPaging.interpret(page(["a", "b", "c"], total: 99, hasMore: true), limit: 2, offset: 0)
        #expect(overfull.state == nil)
        #expect(overfull.sessions.count == 3)
    }

    @Test("A missing total still reports at least one more row")
    func totalFloor() {
        let window = SessionListPaging.interpret(page(["a", "b"], total: 2, hasMore: true), limit: 2, offset: 4)
        #expect(window.state?.total == 7)
    }

    @Test("Refresh never shrinks an expanded list and respects the server clamp")
    func refreshLimit() {
        #expect(SessionListPaging.refreshLimit(loadedCount: 0) == 50)
        #expect(SessionListPaging.refreshLimit(loadedCount: 120) == 120)
        #expect(SessionListPaging.refreshLimit(loadedCount: 900) == 200)
        #expect(SessionListPaging.nextOffset(loadedCount: 50) == 48)
        #expect(SessionListPaging.nextOffset(loadedCount: 1) == 0)
    }

    @Test("Merging overlapping pages has no duplicates, keeps updates and puts pinned first")
    func mergeDeduplicates() {
        let existing = [
            session("p", active: "2026-01-01T00:00:00Z", pinnedAt: "2026-05-01T00:00:00Z"),
            session("x", active: "2026-06-03T00:00:00Z"),
            session("y", active: "2026-06-02T00:00:00Z"),
        ]
        let incoming = [
            session("y", active: "2026-06-09T00:00:00Z"),
            session("z", active: "2026-06-01T00:00:00Z"),
        ]
        let merged = SessionListPaging.merge(existing, incoming)
        #expect(merged.map(\.id) == ["p", "y", "x", "z"])
        #expect(Set(merged.map(\.id)).count == merged.count)
        #expect(merged.first { $0.id == "y" }?.lastActiveAt == "2026-06-09T00:00:00Z")
    }

    @Test("Unloaded count is zero for complete lists and at least one while paging")
    func unloadedCount() {
        #expect(SessionListPaging.unloadedCount(loadedCount: 10, state: nil) == 0)
        #expect(SessionListPaging.unloadedCount(loadedCount: 50, state: SessionPageState(total: 120, hasMore: true)) == 70)
        #expect(SessionListPaging.unloadedCount(loadedCount: 60, state: SessionPageState(total: 50, hasMore: true)) == 1)
    }

    @Test("The feed frontier is the earliest last-loaded row of any partially loaded workspace")
    func feedFrontier() {
        let loaded: [String: [SessionInfo]] = [
            "w1": [session("a1", active: "2026-06-10T00:00:00Z"), session("a2", active: "2026-06-05T00:00:00Z")],
            "w2": [session("b1", active: "2026-06-09T00:00:00Z"), session("b2", active: "2026-06-07T00:00:00Z")],
            "w3": [session("c1", active: "2026-06-01T00:00:00Z")],
        ]
        let states: [String: SessionPageState] = [
            "w1": SessionPageState(total: 9, hasMore: true),
            "w2": SessionPageState(total: 9, hasMore: true),
        ]
        let frontier = SessionListPaging.feedFrontier(loaded: loaded, states: states, in: ["w1", "w2", "w3"])
        #expect(frontier?.workspaceJid == "w2")
        #expect(frontier?.session.id == "b2")

        // Rows at or before the frontier are shown; later rows wait for w2's next page.
        let all = loaded.values.flatMap { $0 }
        let visible = all.filter { SessionListPaging.isWithinFrontier($0, frontier: frontier?.session) }
        #expect(Set(visible.map(\.id)) == ["a1", "b1", "b2"])

        // Complete workspaces do not bound the feed.
        #expect(SessionListPaging.feedFrontier(loaded: loaded, states: [:], in: ["w1", "w2", "w3"]) == nil)
        // Out-of-scope workspaces are ignored.
        #expect(SessionListPaging.feedFrontier(loaded: loaded, states: states, in: ["w3"]) == nil)
    }

    @Test("The frontier uses the server order: pinned rows by activity, not by pin time")
    func frontierPinnedGroupFollowsActivity() {
        let order = SessionOrdering.Order()
        // Pinned later but active earlier: the server lists it after the other pinned row.
        let pinnedLate = session("pl", active: "2026-03-01T00:00:00Z", pinnedAt: "2026-06-01T00:00:00Z")
        let pinnedEarly = session("pe", active: "2026-05-01T00:00:00Z", pinnedAt: "2026-02-01T00:00:00Z")
        let recent = session("r", active: "2026-06-01T00:00:00Z")
        #expect(order.precedes(pinnedEarly, pinnedLate))
        #expect(order.precedes(pinnedLate, recent))
        #expect(!order.precedes(recent, pinnedLate))

        let loaded = ["w1": [pinnedEarly, pinnedLate]]
        let states = ["w1": SessionPageState(total: 5, hasMore: true)]
        let frontier = SessionListPaging.feedFrontier(loaded: loaded, states: states, in: ["w1"], order: order)
        #expect(frontier?.session.id == "pl")
        #expect(SessionListPaging.isWithinFrontier(pinnedEarly, frontier: frontier?.session, order: order))
        #expect(!SessionListPaging.isWithinFrontier(recent, frontier: frontier?.session, order: order))
    }

    @Test("The frontier compares instants, so fractional and plain timestamps in the same second order correctly")
    func frontierMixedTimestampFormats() {
        // As strings "…:00Z" > "…:00.500Z", but the second one is the later instant.
        let plain = session("plain", active: "2026-06-01T10:00:00Z")
        let fractional = session("frac", active: "2026-06-01T10:00:00.500Z")
        let order = SessionOrdering.Order()
        #expect(order.precedes(fractional, plain))

        let loaded = [
            "w1": [fractional],
            "w2": [session("other", active: "2026-06-01T09:00:00Z")],
        ]
        let states = ["w1": SessionPageState(total: 3, hasMore: true)]
        let frontier = SessionListPaging.feedFrontier(loaded: loaded, states: states, in: ["w1", "w2"])
        #expect(frontier?.session.id == "frac")
        // A row one half-second older than the frontier may be preceded by w1's next page.
        #expect(!SessionListPaging.isWithinFrontier(plain, frontier: frontier?.session))
        #expect(SessionListPaging.isWithinFrontier(fractional, frontier: frontier?.session))
    }

    @Test("A refreshed head keeps the loaded tail and drops rows deleted inside its range")
    func mergeRefreshedHeadKeepsTail() {
        let current = (1...6).map { session("r\($0)", active: "2026-06-0\(7 - $0)T00:00:00Z") }
        // r2 was deleted; a new row arrived on top; the head covers through r4.
        let head = [session("new", active: "2026-06-09T00:00:00Z"), current[0], current[2], current[3]]
        let state = SessionPageState(total: 7, hasMore: true)
        let merged = SessionListPaging.mergeRefreshedHead(current: current, head: head, headState: state, keepTail: true)
        let ids = merged.map(\.id)
        #expect(ids == ["new", "r1", "r3", "r4", "r5", "r6"])
    }

    @Test("A complete head or a list not paged in this run is replaced by the head")
    func mergeRefreshedHeadReplaces() {
        let current = (1...4).map { session("r\($0)", active: "2026-06-0\(5 - $0)T00:00:00Z") }
        let head = Array(current.prefix(2))
        let complete = SessionListPaging.mergeRefreshedHead(current: current, head: head, headState: nil, keepTail: true)
        let completeIds = complete.map(\.id)
        #expect(completeIds == ["r1", "r2"])
        let cached = SessionListPaging.mergeRefreshedHead(
            current: current, head: head, headState: SessionPageState(total: 4, hasMore: true), keepTail: false
        )
        let cachedIds = cached.map(\.id)
        #expect(cachedIds == ["r1", "r2"])
    }

    @Test("Spawn rows sort after the head boundary, so a refreshed conversation page keeps them as tail")
    func mergeRefreshedHeadKeepsSpawnTail() {
        let conversation = session("c1", active: "2026-06-01T00:00:00Z")
        let spawn = SessionInfo(id: "sw", name: "sw", kind: "spawn", createdAt: "2026-06-09T00:00:00Z")
        let merged = SessionListPaging.mergeRefreshedHead(
            current: [conversation, spawn],
            head: [conversation],
            headState: SessionPageState(total: 2, hasMore: true),
            keepTail: true
        )
        let ids = merged.map(\.id)
        #expect(ids == ["c1", "sw"])
    }

    @Test("Unified feed tie-breaks equal timestamps with Home workspace first (isHome or isMyHome)")
    func unifiedFeedHomeTieBreakAndUniqueIds() {
        let feishuWs = WorkspaceGroup(
            jid: "feishu:oc_ops_daily", name: "运维群", folder: "ops-feishu", isHome: false, isMyHome: false
        )
        let myHomeWs = WorkspaceGroup(
            jid: "web:home", name: "HappyClaw Home", folder: "home", isHome: false, isMyHome: true
        )
        let legacyHomeWs = WorkspaceGroup(
            jid: "web:home-legacy", name: "Home", folder: "home", isHome: true, isMyHome: false
        )
        let tiedMain = session("main", active: "2026-12-05T11:30:00Z", pinnedAt: "2026-12-05T08:01:00Z")

        // Even though "feishu:oc_ops_daily#main" < "web:home#main" lexicographically, Home sorts first.
        #expect(
            UnifiedFeedOrdering.precedes(
                lhsWorkspace: myHomeWs, lhsSession: tiedMain, lhsId: "web:home#main",
                rhsWorkspace: feishuWs, rhsSession: tiedMain, rhsId: "feishu:oc_ops_daily#main"
            )
        )
        #expect(
            !UnifiedFeedOrdering.precedes(
                lhsWorkspace: feishuWs, lhsSession: tiedMain, lhsId: "feishu:oc_ops_daily#main",
                rhsWorkspace: myHomeWs, rhsSession: tiedMain, rhsId: "web:home#main"
            )
        )
        #expect(
            UnifiedFeedOrdering.precedes(
                lhsWorkspace: legacyHomeWs, lhsSession: tiedMain, lhsId: "web:home-legacy#main",
                rhsWorkspace: feishuWs, rhsSession: tiedMain, rhsId: "feishu:oc_ops_daily#main"
            )
        )

        // Newer activity still beats Home.
        let newerFeishu = session("main", active: "2026-12-05T12:00:00Z", pinnedAt: "2026-12-05T08:01:00Z")
        #expect(
            UnifiedFeedOrdering.precedes(
                lhsWorkspace: feishuWs, lhsSession: newerFeishu, lhsId: "feishu:oc_ops_daily#main",
                rhsWorkspace: myHomeWs, rhsSession: tiedMain, rhsId: "web:home#main"
            )
        )

        // Accessibility identifiers distinguish same session.id across workspaces while preserving prefix
        // and avoiding hyphen ambiguity via the `::` delimiter.
        let homeA11y = UnifiedFeedOrdering.accessibilityIdentifier(workspaceJid: myHomeWs.jid, sessionId: "main")
        let feishuA11y = UnifiedFeedOrdering.accessibilityIdentifier(workspaceJid: feishuWs.jid, sessionId: "main")
        #expect(homeA11y == "feed-session-web:home::main")
        #expect(feishuA11y == "feed-session-feishu:oc_ops_daily::main")
        #expect(homeA11y.hasPrefix("feed-session-"))
        #expect(feishuA11y.hasPrefix("feed-session-"))
        #expect(homeA11y != feishuA11y)
        #expect(
            UnifiedFeedOrdering.accessibilityIdentifier(workspaceJid: "web:a-b", sessionId: "c")
                != UnifiedFeedOrdering.accessibilityIdentifier(workspaceJid: "web:a", sessionId: "b-c")
        )
    }
}
