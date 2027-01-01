import CoreGraphics
import Foundation
import HappyClawCore
@testable import HappyClawChatUI
import HappyClawKit
import Testing

/// A table modelled as rows of known heights: real geometry math, no window.
@MainActor
private final class FakeTableHost: ChatTableViewportHost {
    var rows: [(id: String, height: CGFloat)]
    var originY: CGFloat = 0
    var boundsHeight: CGFloat = 600
    var topInset: CGFloat = 52
    var isLaidOut = true
    var commands: [(ChatTableScrollTarget, Bool)] = []
    var reloads = 0

    init(messageIds: [String], height: CGFloat = 100) {
        rows = [("top", 10)] + messageIds.map { ($0, height) } + [("bottom", 28)]
    }

    func minY(of id: String) -> CGFloat? {
        var y: CGFloat = 0
        for row in rows {
            if row.id == id { return y }
            y += row.height
        }
        return nil
    }

    var tableGeometry: ChatTableGeometry? {
        guard isLaidOut else { return nil }
        var geometry = ChatTableGeometry(
            originY: originY,
            boundsHeight: boundsHeight,
            topInset: topInset,
            contentHeight: rows.reduce(0) { $0 + $1.height }
        )
        var y: CGFloat = 0
        for row in rows {
            let maxY = y + row.height
            if row.id.hasPrefix("m"), maxY > geometry.visibleTop, y < geometry.visibleBottom {
                geometry.visibleMessageRows.append(.init(id: row.id, minY: y, maxY: maxY))
            }
            y = maxY
        }
        return geometry
    }

    func scroll(to target: ChatTableScrollTarget, animated: Bool) -> Bool {
        guard isLaidOut, let geometry = tableGeometry else { return false }
        switch target {
        case .bottom:
            originY = geometry.bottomOriginY
        case let .row(id, anchor), let .part(id, _, anchor):
            guard let minY = minY(of: id), let row = rows.first(where: { $0.id == id }) else { return false }
            originY = geometry.originY(forRowMinY: minY, maxY: minY + row.height, anchor: anchor)
        }
        commands.append((target, animated))
        return true
    }

    func reloadSurface() { reloads += 1 }
}

private func message(_ id: String) -> ChatMessage {
    ChatMessage(id: id, chatJid: "ws:test", sender: "assistant", senderName: "HappyClaw", content: "row \(id)", timestamp: "2026-12-07T00:00:00Z", isFromMe: true)
}

@MainActor
@Suite("TableChatViewportAdapter")
struct TableChatViewportAdapterTests {
    @Test("Commands reach the host; Reduce Motion drops the animation")
    func commandsAndReduceMotion() {
        let host = FakeTableHost(messageIds: (0..<20).map { "m\($0)" })
        let adapter = TableChatViewportAdapter()
        adapter.attach(host)
        adapter.scrollToBottom(animated: true)
        #expect(host.commands.last?.0 == .bottom)
        #expect(host.commands.last?.1 == true)
        adapter.reduceMotion = { true }
        adapter.scrollTo("m3", anchor: .top, animated: true)
        #expect(host.commands.last?.0 == .row("m3", .top))
        #expect(host.commands.last?.1 == false)
        #expect(adapter.pending == nil)
    }

    @Test("A command for a row not in the table yet waits for the next row update")
    func pendingUntilRowsArrive() {
        let host = FakeTableHost(messageIds: ["m1", "m2"])
        let adapter = TableChatViewportAdapter()
        adapter.attach(host)
        adapter.scrollTo("m0", anchor: .top, animated: false)
        #expect(adapter.pending == .init(target: .row("m0", .top), animated: false))
        #expect(host.commands.isEmpty)
        adapter.hostDidUpdate()
        #expect(adapter.pending != nil)
        host.rows.insert(("m0", 100), at: 1)
        adapter.hostDidUpdate()
        #expect(adapter.pending == nil)
        #expect(host.commands.map(\.0) == [.row("m0", .top)])
        // Three short rows fit the band: the table rests at the top, under the toolbar inset.
        #expect(host.originY == -52)
    }

    @Test("Commands before a host or a layout land once it arrives; a new surface drops them")
    func pendingBeforeHost() {
        let adapter = TableChatViewportAdapter()
        adapter.scrollToBottom(animated: false)
        #expect(adapter.distanceFromBottom == nil)
        #expect(adapter.hasVisibleRows == false)
        let host = FakeTableHost(messageIds: (0..<20).map { "m\($0)" })
        host.isLaidOut = false
        adapter.attach(host)
        #expect(adapter.pending != nil)
        host.isLaidOut = true
        adapter.hostDidUpdate()
        #expect(adapter.pending == nil)
        #expect(adapter.distanceFromBottom == 0)

        host.isLaidOut = false
        adapter.scrollToBottom(animated: false)
        adapter.resetMeasurements()
        host.isLaidOut = true
        adapter.hostDidUpdate()
        #expect(host.commands.count == 1)
    }

    @Test("Only the attached host may detach; rebuild reloads in place and lands right away")
    func detachAndRebuild() {
        let first = FakeTableHost(messageIds: ["m1"])
        let second = FakeTableHost(messageIds: ["m1"])
        let adapter = TableChatViewportAdapter()
        adapter.attach(first)
        adapter.attach(second)
        adapter.detach(first)
        #expect(adapter.host === second)
        #expect(adapter.rebuildSurface() == false)
        #expect(second.reloads == 1)
        adapter.detach(second)
        #expect(adapter.host == nil)
    }

    @Test("Geometry answers come from the table: distance, visibility, alignment, top row")
    func geometryQueries() {
        let ids = (0..<30).map { "m\($0)" }
        let host = FakeTableHost(messageIds: ids)
        let adapter = TableChatViewportAdapter()
        adapter.attach(host)
        adapter.scrollTo("m10", anchor: .top, animated: false)
        // m10 starts at 10 + 1000 = 1010; its top sits at the band's top.
        #expect(host.originY == CGFloat(1_010 - 52))
        #expect(adapter.isOnScreen("m10"))
        #expect(adapter.isAnchorAligned("m10"))
        #expect(!adapter.isOnScreen("m0"))
        #expect(adapter.topVisibleId(in: ids.map(message)) == "m10")
        #expect(adapter.hasVisibleRows)
        #expect(adapter.viewportOverlapsContent == true)
        #expect(adapter.measuredContentHeight == 3_038)
        #expect(adapter.distanceFromBottom == CGFloat(3_038 - (1_010 + 548)))

        host.originY = 10_000
        #expect(adapter.viewportOverlapsContent == false)
        #expect(!adapter.hasVisibleRows)
    }
}

/// The scroll controller driving the table adapter against a modelled table.
@MainActor
@Suite("ChatScrollController on the table engine")
struct ChatScrollControllerTableEngineTests {
    @MainActor
    private final class Harness {
        let clock = ManualTestClock()
        let controller: ChatScrollController
        let adapter = TableChatViewportAdapter()
        let host: FakeTableHost
        var messages: [ChatMessage]
        var placement: HCChatScrollPolicy.InitialPlacement = .bottom
        let sessionKey = "ws:test#agent:table"

        init(count: Int = 40) {
            messages = (0..<count).map { message("m\($0)") }
            host = FakeTableHost(messageIds: messages.map(\.id))
            controller = ChatScrollController(clock: clock)
            adapter.attach(host)
            controller.attach(adapter)
            controller.environment = ChatScrollEnvironment(
                messages: { [unowned self] in self.messages },
                activeSessionKey: { [unowned self] in self.sessionKey },
                hasTrailingNonMessageContent: { false },
                isStreaming: { false },
                initialPlacement: { [unowned self] _ in self.placement },
                rememberAnchor: { _, _ in },
                messagesForSession: { [unowned self] _ in self.messages },
                reduceMotion: { false },
                allowsIdleDeceleration: true
            )
        }

        /// What the table's scroll notifications report after a move.
        func reportGeometry() {
            if let bucket = host.tableGeometry?.bottomBucket { controller.handle(.bucketChanged(bucket)) }
        }
    }

    @Test("Opening a session lands on the newest row and settles following it")
    func opensAtBottom() async {
        let h = Harness()
        h.controller.handle(.mount(sessionKey: h.sessionKey))
        h.reportGeometry()
        await h.clock.run(for: .seconds(3))
        #expect(h.host.originY == h.host.tableGeometry?.bottomOriginY)
        #expect(h.adapter.distanceFromBottom == 0)
        #expect(h.controller.followLatch.isFollowing)
        #expect(!h.controller.isSettlingToBottom)
        #expect(h.controller.rebuildCount == 0)
    }

    @Test("A remembered row is restored top-aligned and verified without falling back to the bottom")
    func restoresAnchor() async {
        let h = Harness()
        h.placement = .anchor(messageId: "m12")
        h.controller.handle(.mount(sessionKey: h.sessionKey))
        await h.clock.run(for: .seconds(3))
        #expect(h.adapter.isAnchorAligned("m12"))
        #expect(!h.controller.isRestoringAnchor)
        #expect(!h.controller.followLatch.isFollowing)
        #expect(!h.host.commands.contains { $0.0 == .bottom })
    }

    @Test("Older rows inserted above keep the reader's row in place")
    func prependKeepsRow() async {
        let h = Harness()
        h.placement = .anchor(messageId: "m5")
        h.controller.handle(.mount(sessionKey: h.sessionKey))
        await h.clock.run(for: .seconds(3))
        let ticket = h.controller.beginPagination()
        let older = (0..<10).map { message("m-old\($0)") }
        h.messages.insert(contentsOf: older, at: 0)
        h.host.rows.insert(contentsOf: older.map { ($0.id, CGFloat(80)) }, at: 1)
        h.adapter.hostDidUpdate()
        h.controller.finishPagination(ticket, anchorId: "m5")
        await h.clock.run(for: .milliseconds(200))
        #expect(h.adapter.isAnchorAligned("m5"))
        #expect(h.host.originY == (h.host.minY(of: "m5") ?? 0) - 52)
    }

    @Test("The jump button scrolls to the bottom animated and follows again")
    func jumpButton() async {
        let h = Harness()
        h.placement = .anchor(messageId: "m3")
        h.controller.handle(.mount(sessionKey: h.sessionKey))
        await h.clock.run(for: .seconds(3))
        h.reportGeometry()
        #expect(h.controller.showsJumpToBottom)
        h.controller.perform(.followBottom)
        #expect(h.host.commands.last?.0 == .bottom)
        #expect(h.host.commands.last?.1 == true)
        h.reportGeometry()
        await h.clock.run(for: .seconds(2))
        #expect(h.controller.followLatch.isFollowing)
        #expect(!h.controller.showsJumpToBottom)
    }

    @Test("A stranded viewport is recovered in place and landed again at the bottom")
    func strandedRecovery() async {
        let h = Harness()
        h.controller.handle(.mount(sessionKey: h.sessionKey))
        await h.clock.run(for: .seconds(3))
        h.host.originY = 50_000
        h.reportGeometry()
        await h.clock.run(for: .seconds(3))
        // The table reloads in place (never a remount), so no recovery remount is left pending.
        #expect(h.controller.pendingRecoveryRemount == nil)
        #expect(h.adapter.distanceFromBottom == 0)
        #expect(h.adapter.viewportOverlapsContent == true)
    }
}
