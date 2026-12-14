#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit
import CoreGraphics
import Foundation
import HappyClawCore
@testable import HappyClawFeatures
import HappyClawKit
import SwiftUI
import Testing

/// The real AppKit coordinator, offscreen: diffed row updates, measured heights and anchoring.
@MainActor
@Suite("Mac chat table coordinator", .serialized)
struct MacChatTableCoordinatorTests {
    static let rowHeight: CGFloat = 60
    static let tallHeight: CGFloat = 200

    /// Holds the scroll events the coordinator scheduled for the next run-loop turn.
    @MainActor
    private final class ScrollEventTurns {
        var waiting: [@MainActor () -> Void] = []
    }

    @MainActor
    private final class Fixture {
        let clock = ManualTestClock()
        private let turns = ScrollEventTurns()
        let coordinator: MacChatTableCoordinator
        let adapter = TableChatViewportAdapter()
        let scrollView: ChatTableScrollView
        var followsBottom = true
        var environment = EnvironmentValues()
        var phases: [HCChatScrollPolicy.ScrollPhaseKind] = []
        var buckets: [HCChatScrollPolicy.BottomBucket] = []

        init(width: CGFloat = 420, height: CGFloat = 400) {
            let turns = turns
            coordinator = MacChatTableCoordinator(clock: clock, scheduleScrollEvents: { turns.waiting.append($0) })
            scrollView = coordinator.makeScrollView()
            // Overlay scrollers take no width. The default follows the system setting, which turns to
            // legacy (always-visible) scrollers when a mouse is attached: the clip view then loses the
            // scroller's width once rows overflow, and widths and measured rows differ from run to run.
            scrollView.scrollerStyle = .overlay
            resize(width: width, height: height)
        }

        func resize(width: CGFloat, height: CGFloat) {
            // Again on every resize: AppKit may reset it when the system preference changes mid-run.
            scrollView.scrollerStyle = .overlay
            scrollView.frame = NSRect(x: 0, y: 0, width: width, height: height)
            scrollView.tile()
        }

        func view(_ rows: [ChatTableRow], fresh: Set<String> = []) -> MacChatTableView {
            MacChatTableView(
                rows: rows,
                adapter: adapter,
                followsBottom: followsBottom,
                freshIds: fresh,
                reduceMotion: true,
                rowContent: { row in
                    // "tall" content is taller, so a payload change changes the height.
                    if case let .message(message, _) = row.kind, message.content == "tall" {
                        return AnyView(Color.clear.frame(height: MacChatTableCoordinatorTests.tallHeight))
                    }
                    return AnyView(Color.clear.frame(height: MacChatTableCoordinatorTests.rowHeight))
                },
                onScrollPhase: { [unowned self] _, new in self.phases.append(new) },
                onScrollSample: { [unowned self] _, new in if let bucket = new.bucket { self.buckets.append(bucket) } }
            )
        }

        func update(_ rows: [ChatTableRow], fresh: Set<String> = []) {
            coordinator.update(from: view(rows, fresh: fresh), environment: environment)
        }

        var geometry: ChatTableGeometry? { coordinator.tableGeometry }

        var hasScheduledScrollEvents: Bool { !turns.waiting.isEmpty }

        /// Runs the next run-loop turn: the scroll events reach the page.
        func nextTurn() {
            let work = turns.waiting
            turns.waiting.removeAll()
            for item in work { item() }
        }

        func minY(_ id: String) -> CGFloat? {
            guard let index = coordinator.indexById[id] else { return nil }
            return coordinator.tableView?.rect(ofRow: index).minY
        }
    }

    private static func rows(_ ids: [String], content: [String: String] = [:], liveTurn: Bool = false) -> [ChatTableRow] {
        ChatTableRow.timeline(
            messages: ids.map {
                ChatMessage(id: $0, chatJid: "ws:t", sender: "a", senderName: "A", content: content[$0] ?? "row", timestamp: "2026-12-07T00:00:00Z", isFromMe: true)
            },
            state: { _ in ChatMessageRowState() },
            showsLoadOlder: false,
            isLoadingOlder: false,
            showsConnectionWarning: false,
            showsLiveTurn: liveTurn,
            error: nil
        )
    }

    private static func ids(_ range: Range<Int>) -> [String] { range.map { "m\($0)" } }

    @Test("The first rows open at the bottom with the rows near it measured exactly")
    func opensAtBottomMeasured() throws {
        let f = Fixture()
        f.update(Self.rows(Self.ids(0..<40)))
        let geometry = try #require(f.geometry)
        #expect(f.coordinator.tableView?.numberOfRows == 42)
        #expect(geometry.distanceFromBottom < 0.5)
        #expect(f.coordinator.heights.isExact("m39"))
        #expect(f.coordinator.heights.height(for: "m39") == Self.rowHeight + ChatTableRow.rowSpacing)
        #expect(f.adapter.host === f.coordinator)
        #expect(f.adapter.isOnScreen("m39"))
        f.nextTurn()
        #expect(f.buckets.last?.isWithinReArm == true)
    }

    @Test("A message appended while following keeps the list at the bottom, updating only the new row")
    func appendWhileFollowing() throws {
        let f = Fixture()
        f.update(Self.rows(Self.ids(0..<40)))
        f.update(Self.rows(Self.ids(0..<41)), fresh: ["m40"])
        let geometry = try #require(f.geometry)
        #expect(f.coordinator.tableView?.numberOfRows == 43)
        #expect(geometry.distanceFromBottom < 0.5)
        #expect(f.adapter.isOnScreen("m40"))
    }

    @Test("Older rows inserted above a reader keep the reader's row exactly where it was")
    func prependKeepsReaderRow() throws {
        let f = Fixture()
        f.followsBottom = false
        f.update(Self.rows(Self.ids(10..<40)))
        f.adapter.scrollTo("m20", anchor: .top, animated: false)
        let before = try #require(f.geometry)
        let offsetBefore = try #require(f.minY("m20")) - before.visibleTop
        f.update(Self.rows(Self.ids(0..<40)))
        let after = try #require(f.geometry)
        let offsetAfter = try #require(f.minY("m20")) - after.visibleTop
        #expect(abs(offsetAfter - offsetBefore) < 0.5)
        #expect(f.coordinator.tableView?.numberOfRows == 42)
    }

    @Test("A changed payload reloads and re-measures only that row")
    func reloadChangedRow() throws {
        let f = Fixture()
        f.update(Self.rows(Self.ids(0..<40)))
        f.update(Self.rows(Self.ids(0..<40), content: ["m38": "tall"]))
        #expect(f.coordinator.heights.height(for: "m38") == Self.tallHeight + ChatTableRow.rowSpacing)
        #expect(f.coordinator.heights.height(for: "m37") == Self.rowHeight + ChatTableRow.rowSpacing)
        let index = try #require(f.coordinator.indexById["m38"])
        #expect(f.coordinator.tableView?.rect(ofRow: index).height == Self.tallHeight + ChatTableRow.rowSpacing)
        #expect(try #require(f.geometry).distanceFromBottom < 0.5)
    }

    @Test("The live row growing while following stays pinned; growing above a reader moves nothing they see")
    func reportedHeights() throws {
        let f = Fixture()
        f.update(Self.rows(Self.ids(0..<40), liveTurn: true))
        f.coordinator.cellReportedHeight(ChatTableRow.liveTurnId, 900)
        f.coordinator.flushReportedHeights()
        #expect(try #require(f.geometry).distanceFromBottom < 0.5)
        #expect(f.coordinator.heights.height(for: ChatTableRow.liveTurnId) == 900)

        f.followsBottom = false
        f.update(Self.rows(Self.ids(0..<40), liveTurn: true))
        f.adapter.scrollTo("m20", anchor: .top, animated: false)
        let before = try #require(f.geometry)
        let offsetBefore = try #require(f.minY("m20")) - before.visibleTop
        f.coordinator.cellReportedHeight("m5", 400)
        f.coordinator.cellReportedHeight("unknown-row", 400)
        f.coordinator.flushReportedHeights()
        let after = try #require(f.geometry)
        #expect(abs((try #require(f.minY("m20")) - after.visibleTop) - offsetBefore) < 0.5)
        #expect(f.coordinator.heights.height(for: "unknown-row") == nil)
    }

    @Test("A narrower column makes heights provisional and keeps a following reader at the bottom")
    func widthChange() throws {
        let f = Fixture()
        f.update(Self.rows(Self.ids(0..<40)))
        #expect(f.coordinator.heights.isExact("m39"))
        f.resize(width: 300, height: 400)
        #expect(f.coordinator.heights.width == 300, "clip width \(f.scrollView.contentView.bounds.width), scrollers \(f.scrollView.scrollerStyle == .overlay ? "overlay" : "legacy")")
        #expect(f.coordinator.heights.isExact("m39"))
        #expect(try #require(f.geometry).distanceFromBottom < 0.5)
    }

    @Test("Wheel input reaches the controller as scroll phases; dismantling detaches the adapter")
    func phasesAndDismantle() {
        let f = Fixture()
        f.update(Self.rows(Self.ids(0..<5)))
        f.coordinator.liveScrollDidStart()
        f.coordinator.handlePhaseInput(.wheel(phase: .none, momentum: .began))
        f.coordinator.liveScrollDidEnd()
        f.nextTurn()
        #expect(f.phases == [.interacting, .decelerating, .idle])
        f.coordinator.dismantle()
        #expect(f.adapter.host == nil)
        #expect(f.coordinator.tableView?.dataSource == nil)
    }

    @Test("While idle, the remaining rows are measured a few at a time; a reader's row stays put")
    func idlePrefetch() async throws {
        let f = Fixture()
        f.followsBottom = false
        f.update(Self.rows(Self.ids(0..<60)))
        #expect(!f.coordinator.heights.isExact("m0"), "width \(f.coordinator.heights.width), visible top \(f.geometry?.visibleTop ?? -1), from bottom \(f.geometry?.distanceFromBottom ?? -1)")
        f.adapter.scrollTo("m50", anchor: .top, animated: false)
        let offsetBefore = try #require(f.minY("m50")) - (try #require(f.geometry)).visibleTop
        await f.clock.run(for: .seconds(3))
        #expect(f.coordinator.heights.isExact("m0"))
        let offsetAfter = try #require(f.minY("m50")) - (try #require(f.geometry)).visibleTop
        #expect(abs(offsetAfter - offsetBefore) < 0.5)
    }

    @Test("Rows that arrive before the table has a size land at the bottom once it has one")
    func rowsBeforeSize() throws {
        let f = Fixture(width: 0, height: 0)
        f.update(Self.rows(Self.ids(0..<40)))
        #expect(f.coordinator.opensAtBottomWhenSized)
        f.resize(width: 420, height: 400)
        #expect(!f.coordinator.opensAtBottomWhenSized)
        #expect(try #require(f.geometry).distanceFromBottom < 0.5)
    }

    /// Should-fix review: `update → apply → restore → viewportDidChange` used to call the page's
    /// `onScrollSample` synchronously, writing SwiftUI state during `updateNSView`.
    @Test("Rows applied in an update report their geometry on the next run-loop turn, not during the update")
    func scrollSamplesWaitForTheNextTurn() {
        let f = Fixture()
        f.update(Self.rows(Self.ids(0..<40)))
        #expect(f.buckets.isEmpty)
        #expect(f.hasScheduledScrollEvents)
        f.nextTurn()
        #expect(f.buckets.count == 1)
        // Several updates within one turn reach the page as one sample.
        f.update(Self.rows(Self.ids(0..<41)))
        f.update(Self.rows(Self.ids(0..<42)))
        #expect(f.buckets.count == 1)
        f.nextTurn()
        #expect(f.buckets.count <= 2)
        #expect(!f.hasScheduledScrollEvents)
    }

    @Test("A dismantled table delivers nothing that was still waiting")
    func dismantleDropsWaitingEvents() {
        let f = Fixture()
        f.update(Self.rows(Self.ids(0..<40)))
        f.coordinator.dismantle()
        f.nextTurn()
        #expect(f.buckets.isEmpty)
    }
    /// A fixture whose row `m20` is a 2,000 pt reply with a long code block whose header sits
    /// 100 pt into the row, scrolled so the band's top is `headerScreenY` below that header.
    private func foldFixture(headerScreenY: CGFloat, store: ChatRowUIStateStore) throws -> Fixture {
        let f = Fixture()
        f.followsBottom = false
        f.environment.chatRowUIState = store
        f.update(Self.rows(Self.ids(0..<40)))
        f.coordinator.cellReportedHeight("m20", 2_000)
        f.coordinator.flushReportedHeights()
        let header = try #require(f.minY("m20")) + 100
        let geometry = try #require(f.geometry)
        f.coordinator.setOrigin(header - geometry.topInset - headerScreenY, animated: false)
        return f
    }

    private func headerScreenY(_ f: Fixture) throws -> CGFloat {
        try #require(f.minY("m20")) + 100 - (try #require(f.geometry)).visibleTop
    }

    @Test("Collapsing a code block read deep inside brings its header to the top; a visible header stays still")
    func foldLandsOnHeader() throws {
        let store = ChatRowUIStateStore()
        let deep = try foldFixture(headerScreenY: -1_200, store: store)
        store.noteFold(scope: "m20", part: HCCodeFold.stateKey(markdownBlock: 1), expanding: false, headerMinYInRow: 100)
        deep.coordinator.cellReportedHeight("m20", 700)
        deep.coordinator.flushReportedHeights()
        #expect(abs(try headerScreenY(deep)) < 0.5)

        let visible = try foldFixture(headerScreenY: 80, store: store)
        store.noteFold(scope: "m20", part: HCCodeFold.stateKey(markdownBlock: 1), expanding: false, headerMinYInRow: 100)
        visible.coordinator.cellReportedHeight("m20", 700)
        visible.coordinator.flushReportedHeights()
        #expect(abs(try headerScreenY(visible) - 80) < 0.5)

        // Expanding keeps the header (and the lines under it) where they were.
        store.noteFold(scope: "m20", part: HCCodeFold.stateKey(markdownBlock: 1), expanding: true, headerMinYInRow: 100)
        visible.coordinator.cellReportedHeight("m20", 2_400)
        visible.coordinator.flushReportedHeights()
        #expect(abs(try headerScreenY(visible) - 80) < 0.5)
    }

    @Test("A fold made before the table existed is not landed by it")
    func staleFoldIsIgnored() throws {
        let store = ChatRowUIStateStore()
        store.noteFold(scope: "m20", part: HCCodeFold.stateKey(markdownBlock: 1), expanding: false, headerMinYInRow: 100)
        let f = try foldFixture(headerScreenY: -1_200, store: store)
        let originBefore = try #require(f.geometry).originY
        // The row shrinks for another reason (it streamed, an image loaded): no landing on the header.
        f.coordinator.cellReportedHeight("m20", 700)
        f.coordinator.flushReportedHeights()
        #expect(abs(try headerScreenY(f)) > 100)
        #expect(try #require(f.geometry).originY <= originBefore + 0.5)
    }
}
#endif
