import XCTest
import UIKit

/// End-to-end regressions for three reports on TestFlight build 0.4.1 (250) (2026-12-14):
/// 1. The chat page sometimes would not scroll: swipe-to-quote kept vertical drags of about
///    600 pt/s or faster that started on a reply from the list.
/// 2. Dragging a wide table to the left (to see its other columns) quoted the whole reply into
///    the composer instead of only scrolling the table.
/// 3. A reply stayed shifted left, both edges cut off, after a swipe.
///
/// `--demo-wide-content` appends four replies (`DemoHub.WideContent`): prose above a table wider
/// than the screen, a code block wider than the screen, and plain prose. Rows are found by their
/// accessibility identifier (`chat-message-<id>`; text inside rows of the collection list is not
/// always in the accessibility tree); page movement is read from the list's own vertical scroll
/// indicator. Every drag is a real touch on the simulator.
final class HappyClawSwipeAndScrollUITests: XCTestCase {
    private enum Row {
        static let table = "chat-message-demo-wide-table"
        static let code = "chat-message-demo-wide-code"
        static let prose = "chat-message-demo-wide-prose"
        /// Part rows of the long reply: `chat-message-demo-wide-long` (first part) and
        /// `chat-message-demo-wide-long-part-<n>`; its table is at the bottom of the last part.
        static let longPrefix = "chat-message-demo-wide-long"
    }

    private static let launchArgs = ["--demo", "--open-chat", "--demo-long-history=40", "--demo-wide-content", "--reset-read-anchors"]

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    // MARK: - Problem 2: dragging a table / code left scrolls it, never quotes

    @MainActor
    func testSlowLeftDragOnWideTableDoesNotQuote() throws {
        try assertLeftDragDoesNotQuote(row: Row.table, zone: .tableBand, velocity: XCUIGestureVelocity(250), name: "table-slow")
    }

    @MainActor
    func testFastLeftFlickOnWideTableDoesNotQuote() throws {
        try assertLeftDragDoesNotQuote(row: Row.table, zone: .tableBand, velocity: .fast, name: "table-fast")
    }

    /// The case from the report: a table at the end of a long reply the list splits into parts.
    @MainActor
    func testLeftDragOnTableInLastPartOfLongReplyDoesNotQuote() throws {
        let app = launch()
        let id = try lastPartID(app)
        try assertLeftDragDoesNotQuote(app: app, row: id, zone: .tableBand, velocity: XCUIGestureVelocity(300), name: "long-table")
    }

    /// Control: the same detection must see a quote when there is one.
    @MainActor
    func testLeftSwipeOnProseQuotes() throws {
        let app = launch()
        let row = try visibleRow(app, Row.prose)
        swipeLeft(app, on: row, at: .middle, dx: -160, velocity: XCUIGestureVelocity(500))
        XCTAssertTrue(quoteBanner(app).waitForExistence(timeout: 4), "Swiping left on prose must quote the reply")
        attach(app, "prose-quoted")
        assertRowAtRest(app, Row.prose, "after quoting")
    }

    /// Prose above the table in the same reply still quotes (the table's exclusion must not cover it).
    @MainActor
    func testLeftSwipeOnProseAboveTableQuotes() throws {
        let app = launch()
        let row = try visibleRow(app, Row.table, zone: .top)
        swipeLeft(app, on: row, at: .top, dx: -160, velocity: XCUIGestureVelocity(500))
        XCTAssertTrue(quoteBanner(app).waitForExistence(timeout: 4), "Swiping left on the prose above a table must quote the reply")
        assertRowAtRest(app, Row.table, "after quoting")
    }

    // MARK: - Problem 1: the page still scrolls after a sideways swipe and while streaming

    @MainActor
    func testPageScrollsAfterSwipingTheTableSideways() throws {
        let app = launch()
        let table = try visibleRow(app, Row.table, zone: .tableBand)
        swipeLeft(app, on: table, at: .tableBand, dx: -220, velocity: XCUIGestureVelocity(300))
        if quoteBanner(app).waitForExistence(timeout: 1) { app.buttons["取消引用"].firstMatch.tap() }
        let row = try visibleRow(app, Row.table, zone: .tableBand)
        let before = scrollPosition(app)
        drag(app, from: Zone.tableBand.point(in: row.frame, screenWidth: screenWidth(app)), by: CGVector(dx: 0, dy: 260), velocity: XCUIGestureVelocity(500))
        XCTAssertGreaterThan(before, scrollPosition(app) + 0.5, "After swiping the table sideways the page must still scroll")
    }

    /// A quick vertical drag that starts on a reply scrolls the page (swipe-to-quote used to keep it).
    @MainActor
    func testQuickVerticalDragsOnAReplyScrollThePage() throws {
        for speed in [600.0, 1200.0] {
            let app = launch()
            let jump = jumpButton(app)
            XCTAssertFalse(jump.exists, "The conversation must open at the bottom")
            let start = CGPoint(x: screenWidth(app) * 0.5, y: visibleBand(app).top + 80)
            let startsOnAReply = app.chatMessageList.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier BEGINSWITH 'chat-message-demo-'"))
                .allElementsBoundByIndex.contains { $0.frame.contains(start) }
            XCTAssertTrue(startsOnAReply, "The drag must start on a reply: the space between rows always scrolled")
            drag(app, from: start, by: CGVector(dx: 0, dy: 260), velocity: XCUIGestureVelocity(speed))
            XCTAssertTrue(jump.waitForExistence(timeout: 2), "A \(Int(speed)) pt/s drag on a reply must scroll the page")
        }
    }

    /// While a reply streams, a drag up into the history stays there instead of snapping back.
    @MainActor
    func testPageScrollsWhileAReplyIsStreaming() throws {
        let app = launch(extra: ["--demo-long-reply", "--demo-autostream=2", "--demo-token-ms=60"])
        XCTAssertTrue(app.buttons["停止生成"].waitForExistence(timeout: 20), "A reply must be streaming")
        Thread.sleep(forTimeInterval: 3)
        let jump = jumpButton(app)
        let band = visibleBand(app)
        for _ in 0..<3 where !jump.exists {
            drag(app, from: CGPoint(x: screenWidth(app) * 0.5, y: band.top + 80), by: CGVector(dx: 0, dy: 260), velocity: XCUIGestureVelocity(600))
        }
        XCTAssertTrue(jump.waitForExistence(timeout: 3), "Dragging up during streaming must leave the bottom")
        Thread.sleep(forTimeInterval: 2.5)
        attach(app, "streaming-after-drag")
        XCTAssertTrue(jump.exists, "While streaming, the page must stay where the reader scrolled")
    }

    // MARK: - Problem 3: a reply never stays shifted left

    /// The stuck-row check must see a stuck row: `--ui-test-stuck-swipe-offset` shifts every row
    /// by 40 pt the way a stuck swipe did.
    @MainActor
    func testStuckRowCheckSeesAShiftedRow() throws {
        let app = launch(extra: ["--ui-test-stuck-swipe-offset"])
        _ = try visibleRow(app, Row.prose)
        let shift = try XCTUnwrap(swipeShift(app, Row.prose), "The moving part of the row must be in the accessibility tree")
        XCTAssertEqual(shift, 40, accuracy: 2, "The check must measure the part of the row that moves with the swipe")
        attach(app, "deliberately-shifted")
    }

    @MainActor
    func testHeldShortSwipeSpringsBack() throws {
        let app = launch()
        let row = try visibleRow(app, Row.prose)
        swipeLeft(app, on: row, at: .middle, dx: -26, velocity: XCUIGestureVelocity(150), hold: 1.5)
        if quoteBanner(app).exists { app.buttons["取消引用"].firstMatch.tap() }
        assertRowAtRest(app, Row.prose, "after a held short swipe")
    }

    @MainActor
    func testSwipeTurningIntoVerticalScrollSpringsBack() throws {
        let app = launch()
        let row = try visibleRow(app, Row.prose)
        // A steep drag that leans left: the list scrolls and swipe-to-quote must stay out of it.
        let start = Zone.middle.point(in: row.frame, screenWidth: screenWidth(app))
        drag(app, from: start, by: CGVector(dx: -45, dy: 220), velocity: XCUIGestureVelocity(400))
        if quoteBanner(app).waitForExistence(timeout: 1) { app.buttons["取消引用"].firstMatch.tap() }
        assertRowAtRest(app, Row.prose, "after a swipe that turned into a scroll")
    }

    /// Swipes on a reply while another reply streams below it, so the list re-lays out (and rows
    /// are reconfigured) during every drag.
    @MainActor
    func testSwipesDuringStreamingSpringBack() throws {
        let app = launch(extra: ["--demo-long-reply", "--demo-autostream=8", "--demo-token-ms=40"])
        _ = try visibleRow(app, Row.prose)
        // Swipe the prose row repeatedly while a reply streams below it.
        XCTAssertTrue(app.buttons["停止生成"].waitForExistence(timeout: 20), "A reply must be streaming")
        for (dx, hold) in [(-40.0, 1.2), (-70.0, 0.1), (-30.0, 0.6), (-55.0, 0.0)] {
            guard let current = try? visibleRow(app, Row.prose) else { break }
            swipeLeft(app, on: current, at: .middle, dx: dx, velocity: XCUIGestureVelocity(300), hold: hold)
            if quoteBanner(app).waitForExistence(timeout: 1) { app.buttons["取消引用"].firstMatch.tap() }
            assertRowAtRest(app, Row.prose, "after a \(Int(-dx)) pt swipe during streaming")
        }
        attach(app, "streaming-after-swipes")
    }

    // MARK: - Scrolling up never skips rows

    /// Rows above the viewport replace their estimated height as they scroll in. That shift was
    /// compensated twice, and one short drag jumped over the table and code replies to messages far
    /// above. A row on screen before a drag must have moved by about the drag.
    @MainActor
    func testScrollingUpNeverSkipsRows() throws {
        let app = launch()
        for step in 1...12 {
            let band = visibleBand(app)
            let rows = app.chatMessageList.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier BEGINSWITH 'chat-message-demo-'"))
                .allElementsBoundByIndex.map { (id: $0.identifier, minY: $0.frame.minY, maxY: $0.frame.maxY) }
                .filter { $0.maxY > band.top && $0.minY < band.bottom }
            let top = try XCTUnwrap(rows.min { $0.minY < $1.minY }, "Rows must be visible before drag \(step)")
            position(app, by: 220)
            let row = rowElement(app, top.id)
            guard row.exists else {
                attach(app, "row-skipped-\(step)")
                return XCTFail("Drag \(step) skipped past \(top.id), at \(Int(top.minY)) before it (viewport \(Int(band.top))-\(Int(band.bottom)))")
            }
            let moved = row.frame.minY - top.minY
            // On a busy machine the hold at the end is lost and the list coasts from 250 pt/s, which
            // adds 250 x 0.5 = 125 pt. Skipping a tall reply moves it much further, or off the tree.
            XCTAssertTrue((100...380).contains(moved), "Drag \(step) moved \(top.id) by \(Int(moved)) pt instead of about 220")
        }
    }

    // MARK: - Helpers

    enum Zone: CustomStringConvertible {
        case top, middle, tableBand
        var description: String {
            switch self { case .top: "top"; case .middle: "middle"; case .tableBand: "table" }
        }
        /// The table is the last block of its reply: the band just above the row's action footer.
        func point(in frame: CGRect, screenWidth: CGFloat) -> CGPoint {
            let x = min(screenWidth * 0.7, frame.maxX - 40)
            switch self {
            case .top: return CGPoint(x: x, y: frame.minY + 50)
            case .middle: return CGPoint(x: x, y: frame.midY)
            case .tableBand: return CGPoint(x: x, y: frame.maxY - 150)
            }
        }
    }

    /// The identifier of the long reply's last part row: scrolling up from the bottom, the first
    /// of its parts to appear is the last one.
    @MainActor
    private func lastPartID(_ app: XCUIApplication) throws -> String {
        func number(_ id: String) -> Int {
            id.hasPrefix(Row.longPrefix + "-part-") ? Int(id.dropFirst((Row.longPrefix + "-part-").count)) ?? 0 : 0
        }
        for _ in 0..<12 {
            let ids = app.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier BEGINSWITH %@", Row.longPrefix))
                .allElementsBoundByIndex.map(\.identifier)
            if let last = ids.max(by: { number($0) < number($1) }), number(last) > 0 { return last }
            position(app, by: 220)
        }
        attach(app, "long-reply-parts-not-found")
        XCTFail("The long reply must be drawn as several part rows")
        return Row.longPrefix
    }

    @MainActor
    private func assertLeftDragDoesNotQuote(row rowID: String, zone: Zone, velocity: XCUIGestureVelocity, name: String) throws {
        try assertLeftDragDoesNotQuote(app: launch(), row: rowID, zone: zone, velocity: velocity, name: name)
    }

    @MainActor
    private func assertLeftDragDoesNotQuote(app: XCUIApplication, row rowID: String, zone: Zone, velocity: XCUIGestureVelocity, name: String) throws {
        let row = try visibleRow(app, rowID, zone: zone)
        attach(app, "\(name)-before")
        swipeLeft(app, on: row, at: zone, dx: -220, velocity: velocity)
        attach(app, "\(name)-after")
        XCTAssertFalse(quoteBanner(app).waitForExistence(timeout: 2), "Dragging \(name) left must not quote the reply")
        assertRowAtRest(app, rowID, "after dragging \(name) left")
    }

    @MainActor
    private func launch(extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.happyClaw()
        app.launchArguments = Self.launchArgs + extra
        app.launch()
        XCTAssertTrue(app.chatChromeAnchor.waitForExistence(timeout: 30), "Demo chat must render")
        XCTAssertTrue(app.chatMessageList.waitForExistence(timeout: 20), "Message list must exist")
        return app
    }

    @MainActor
    private func rowElement(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    /// Scrolls (dragging on the screen's left margin) until the row's middle is in the visible band.
    @MainActor
    private func visibleRow(_ app: XCUIApplication, _ id: String, zone: Zone = .middle) throws -> XCUIElement {
        let row = rowElement(app, id)
        // The long reply below the table is about twice as tall on a phone as on an iPad.
        for _ in 0..<24 {
            let band = visibleBand(app)
            if row.exists {
                let y = zone.point(in: row.frame, screenWidth: screenWidth(app)).y
                if y > band.top + 30 && y < band.bottom - 30 { return row }
                let delta = max(-220, min(220, (band.top + band.bottom) / 2 - y))
                position(app, by: delta)
            } else {
                // The wide replies sit at the end of the conversation: scroll towards older messages.
                _ = band
                position(app, by: 220)
            }
        }
        attach(app, "row-not-visible-\(id.suffix(5))")
        XCTFail("Row \(id) could not be brought into view")
        return row
    }

    /// How far left the row is drawn by its swipe (0 at rest), read from the DEBUG-only
    /// `chat-row-swipe-offset` probe: accessibility frames do not follow SwiftUI's `.offset`, so a
    /// frame comparison could never see a stuck row. `nil` when the row is not in the tree.
    @MainActor
    private func swipeShift(_ app: XCUIApplication, _ id: String) -> CGFloat? {
        let row = rowElement(app, id)
        let probe = row.descendants(matching: .any).matching(identifier: "chat-row-swipe-offset").firstMatch
        guard row.exists, probe.exists, let value = probe.value as? String, let offset = Double(value) else { return nil }
        return CGFloat(-offset)
    }

    @MainActor
    private func assertRowAtRest(_ app: XCUIApplication, _ id: String, _ context: String) {
        // Bring the row back on screen if the drag scrolled it away: a row out of view is not
        // evidence that it sprang back.
        _ = try? visibleRow(app, id)
        var shift = swipeShift(app, id)
        let atRest = UITestWaits.until(timeout: 3) {
            shift = swipeShift(app, id)
            return shift.map { abs($0) < 1.5 } ?? false
        }
        if !atRest { attach(app, "row-shifted-\(id.suffix(5))") }
        XCTAssertTrue(atRest, "Row \(id) must spring back \(context) (shifted \(shift.map { "\($0)" } ?? "unknown") pt)")
    }

    /// The list's vertical scroll position in percent (0 = top, 100 = bottom), from its scroll indicator.
    @MainActor
    private func scrollPosition(_ app: XCUIApplication) -> Double {
        let indicator = app.chatMessageList.children(matching: .other)
            .matching(NSPredicate(format: "label BEGINSWITH %@ OR label BEGINSWITH %@", "垂直滚动条", "Vertical scroll bar"))
            .firstMatch
        guard indicator.exists, let value = indicator.value as? String else { return -1 }
        return Double(value.filter { $0.isNumber || $0 == "." }) ?? -1
    }

    @MainActor
    private func jumpButton(_ app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "回到底部")).firstMatch
    }

    @MainActor
    private func quoteBanner(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label == %@ OR label == %@", "取消引用", "引用助手回复")).firstMatch
    }

    @MainActor
    private func screenWidth(_ app: XCUIApplication) -> CGFloat {
        app.windows.firstMatch.frame.width
    }

    /// The list's visible band: below the navigation bar, above the composer.
    @MainActor
    private func visibleBand(_ app: XCUIApplication) -> (top: CGFloat, bottom: CGFloat) {
        let list = app.chatMessageList.frame
        let nav = app.navigationBars.firstMatch
        let compactTop = app.descendants(matching: .any).matching(identifier: "compact-floating-top-capsule").firstMatch
        let navBottom = nav.exists ? nav.frame.maxY : (compactTop.exists ? compactTop.frame.maxY : list.minY)
        let input = app.descendants(matching: .any).matching(identifier: "chat-composer-input").firstMatch
        let compactBottom = app.descendants(matching: .any).matching(identifier: "compact-floating-composer-capsule").firstMatch
        let composerTop = input.exists ? input.frame.minY - 24 : (compactBottom.exists ? compactBottom.frame.minY - 12 : list.maxY)
        return (max(list.minY, navBottom) + 20, min(list.maxY, composerTop) - 20)
    }

    /// A slow drag on the screen's left margin that is held at its end, so the list does not coast:
    /// moves the content by about `dy` (positive shows older messages).
    @MainActor
    private func position(_ app: XCUIApplication, by dy: CGFloat) {
        let band = visibleBand(app)
        let mid = (band.top + band.bottom) / 2
        let x = app.chatMessageList.frame.minX + 6
        drag(app, from: CGPoint(x: x, y: mid - dy / 2), by: CGVector(dx: 0, dy: dy), velocity: XCUIGestureVelocity(250), hold: 0.4, settle: 0.6)
    }

    @MainActor
    private func swipeLeft(_ app: XCUIApplication, on row: XCUIElement, at zone: Zone, dx: CGFloat, velocity: XCUIGestureVelocity, hold: TimeInterval = 0.05) {
        drag(app, from: zone.point(in: row.frame, screenWidth: screenWidth(app)), by: CGVector(dx: dx, dy: 0), velocity: velocity, hold: hold)
    }

    @MainActor
    private func drag(_ app: XCUIApplication, from point: CGPoint, by delta: CGVector, velocity: XCUIGestureVelocity, hold: TimeInterval = 0.05, settle: TimeInterval = 1.0) {
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let start = origin.withOffset(CGVector(dx: point.x, dy: point.y))
        let end = origin.withOffset(CGVector(dx: point.x + delta.dx, dy: point.y + delta.dy))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: velocity, thenHoldForDuration: hold)
        if settle > 0 { Thread.sleep(forTimeInterval: settle) }
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
