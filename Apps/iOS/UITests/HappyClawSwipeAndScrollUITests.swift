import XCTest
import UIKit

/// End-to-end regressions for two reports from TestFlight build 0.4.1 (250) (2026-12-14):
/// 1. Dragging a wide table to the left (to see its other columns) quoted the whole reply into
///    the composer instead of only scrolling the table.
/// 2. The chat page sometimes would not scroll.
///
/// `--demo-wide-content` appends one reply with a code line and a table that are both wider than
/// the screen (`DemoHub.WideContentMarkers`). Every drag here is a real touch on the simulator.
final class HappyClawSwipeAndScrollUITests: XCTestCase {
    private enum Marker {
        static let intro = "宽内容滑动测试"
        static let code = "代码块横向滚动标记"
        static let tableLead = "下面这张表格比屏幕宽"
        static let firstCell = "第一行"
        static let thirdCell = "第三行"
        static let lastHeader = "表尾列标记"
        static let closing = "正文结尾段落"
    }

    private static let launchArgs = ["--demo", "--demo-long-history=40", "--demo-wide-content", "--reset-read-anchors"]

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    // MARK: - Problem 2: swiping a table / code left must scroll it, not quote

    @MainActor
    func testSlowLeftDragOnWideTableScrollsTableWithoutQuoting() throws {
        try assertLeftDragOnTableScrollsWithoutQuoting(velocity: XCUIGestureVelocity(250), label: "slow")
    }

    @MainActor
    func testFastLeftFlickOnWideTableScrollsTableWithoutQuoting() throws {
        try assertLeftDragOnTableScrollsWithoutQuoting(velocity: .fast, label: "fast")
    }

    @MainActor
    func testLeftDragOnWideCodeLineScrollsCodeWithoutQuoting() throws {
        let app = launch()
        let code = element(app, Marker.code)
        XCTAssertTrue(code.waitForExistence(timeout: 15), "The wide code line must render")
        bringIntoView(app, code)
        let screen = screenWidth(app)
        guard code.frame.maxX > screen + 20 else {
            throw XCTSkip("The code line wraps instead of scrolling sideways (frame \(code.frame)); nothing to scroll")
        }
        let lead = element(app, "第 12 段说明")
        let leadBefore = lead.exists ? lead.frame.minX : 0
        let codeBefore = code.frame.minX

        drag(app, from: CGPoint(x: screen * 0.75, y: code.frame.midY), by: CGVector(dx: -220, dy: 0), velocity: XCUIGestureVelocity(250))
        attach(app, "code-after-left-drag")

        XCTAssertFalse(quoteBanner(app).waitForExistence(timeout: 2), "Dragging a wide code line left must not quote the reply")
        XCTAssertLessThan(code.frame.minX, codeBefore - 60, "Dragging a wide code line left must scroll it")
        XCTAssertTrue(
            UITestWaits.until(timeout: 3) { !lead.exists || abs(lead.frame.minX - leadBefore) < 2 },
            "The message row must not stay shifted after the drag"
        )
    }

    /// Control: the detection above must be able to see a quote at all.
    @MainActor
    func testLeftSwipeOnProseStillQuotes() throws {
        let app = launch()
        let closing = element(app, Marker.closing)
        XCTAssertTrue(closing.waitForExistence(timeout: 15), "The closing paragraph must render")
        bringIntoView(app, closing)
        let screen = screenWidth(app)

        drag(app, from: CGPoint(x: screen * 0.7, y: closing.frame.midY), by: CGVector(dx: -150, dy: 0), velocity: XCUIGestureVelocity(400))
        XCTAssertTrue(quoteBanner(app).waitForExistence(timeout: 4), "Swiping left on prose must still quote the reply")
        attach(app, "prose-quoted")
        app.buttons["取消引用"].firstMatch.tap()
    }

    // MARK: - Problem 1: the page must scroll whatever the drag starts on

    @MainActor
    func testVerticalDragsScrollThePageFromProseTableAndCode() throws {
        let failures = verticalDragFailures(engineArgs: [])
        XCTAssertTrue(failures.isEmpty, "Vertical drags must scroll the page:\n" + failures.joined(separator: "\n"))
    }

    /// Same drags with swipe-to-quote removed from every row (`--ui-test-no-swipe-quote`), to tell
    /// whether its drag gesture is what keeps the page still.
    @MainActor
    func testVerticalDragsScrollThePageWithoutSwipeToQuote() throws {
        let failures = verticalDragFailures(engineArgs: ["--ui-test-no-swipe-quote"])
        XCTAssertTrue(failures.isEmpty, "Vertical drags must scroll the page (no swipe-to-quote):\n" + failures.joined(separator: "\n"))
    }

    /// Same drags on the SwiftUI list engine (`--chat-list-engine=swiftui`), to tell an engine bug
    /// from a gesture bug.
    @MainActor
    func testVerticalDragsScrollThePageOnSwiftUIEngine() throws {
        let failures = verticalDragFailures(engineArgs: ["--chat-list-engine=swiftui"])
        XCTAssertTrue(failures.isEmpty, "Vertical drags must scroll the page (SwiftUI engine):\n" + failures.joined(separator: "\n"))
    }

    @MainActor
    private func verticalDragFailures(engineArgs: [String]) -> [String] {
        let app = launch(extra: engineArgs)
        XCTAssertTrue(element(app, Marker.closing).waitForExistence(timeout: 15), "The wide reply must render")

        struct Attempt { let zone: String; let velocity: XCUIGestureVelocity; let dx: CGFloat; let name: String }
        var attempts: [Attempt] = []
        for zone in [Marker.closing, Marker.thirdCell, Marker.code] {
            attempts.append(Attempt(zone: zone, velocity: XCUIGestureVelocity(250), dx: 0, name: "slow"))
            attempts.append(Attempt(zone: zone, velocity: XCUIGestureVelocity(1500), dx: 0, name: "flick1500"))
            attempts.append(Attempt(zone: zone, velocity: .fast, dx: 0, name: "fast"))
            attempts.append(Attempt(zone: zone, velocity: XCUIGestureVelocity(500), dx: -45, name: "diagonal-left"))
            attempts.append(Attempt(zone: zone, velocity: XCUIGestureVelocity(500), dx: 45, name: "diagonal-right"))
        }

        var failures: [String] = []
        for attempt in attempts {
            returnToBottom(app)
            let start = element(app, attempt.zone)
            guard start.waitForExistence(timeout: 5) else { failures.append("\(attempt.zone): not found"); continue }
            bringIntoView(app, start)
            guard start.exists else { failures.append("\(attempt.zone): left the hierarchy"); continue }
            let before = start.frame.minY
            let x = min(screenWidth(app) * 0.6, max(start.frame.midX, 60))
            drag(app, from: CGPoint(x: x, y: start.frame.midY), by: CGVector(dx: attempt.dx, dy: 240), velocity: attempt.velocity, settle: 0)
            // Sample right away: a page that moves and is then pulled back shows up as maxMoved > final.
            var maxMoved: CGFloat = 0
            var lastMoved: CGFloat = 0
            let sampleEnd = Date().addingTimeInterval(2)
            while Date() < sampleEnd {
                if start.exists {
                    lastMoved = start.frame.minY - before
                    maxMoved = max(maxMoved, lastMoved)
                }
                RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            }
            if lastMoved < 80 {
                failures.append("drag started on \"\(attempt.zone)\" (\(attempt.name)): max \(Int(maxMoved)) pt, final \(Int(lastMoved)) pt")
                attach(app, "no-scroll-\(attempt.name)-\(attempt.zone.prefix(4))")
            }
            if quoteBanner(app).exists {
                failures.append("drag started on \"\(attempt.zone)\" (\(attempt.name)) quoted the reply")
                app.buttons["取消引用"].firstMatch.tap()
            }
        }
        return failures
    }

    @MainActor
    func testPageScrollsAfterSwipingTheTableSideways() throws {
        let app = launch()
        let firstCell = element(app, Marker.firstCell)
        XCTAssertTrue(firstCell.waitForExistence(timeout: 15), "The wide table must render")
        bringIntoView(app, firstCell)
        let screen = screenWidth(app)
        drag(app, from: CGPoint(x: screen * 0.75, y: firstCell.frame.midY), by: CGVector(dx: -220, dy: 0), velocity: XCUIGestureVelocity(250))
        if quoteBanner(app).waitForExistence(timeout: 1) { app.buttons["取消引用"].firstMatch.tap() }

        let closing = element(app, Marker.closing)
        bringIntoView(app, closing)
        let before = closing.frame.minY
        drag(app, from: CGPoint(x: screen * 0.5, y: closing.frame.midY), by: CGVector(dx: 0, dy: 240), velocity: XCUIGestureVelocity(400))
        attach(app, "after-sideways-then-vertical")
        XCTAssertTrue(
            UITestWaits.until(timeout: 2) { closing.exists && closing.frame.minY - before > 80 },
            "After swiping the table sideways the page must still scroll"
        )
    }

    /// While a reply streams, a drag up into the history must stay there instead of being pulled
    /// back to the newest text on every token.
    @MainActor
    func testPageScrollsWhileAReplyIsStreaming() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--demo", "--demo-long-history=40", "--reset-read-anchors",
                               "--demo-long-reply", "--demo-autostream=2", "--demo-token-ms=60"]
        app.launch()
        XCTAssertTrue(app.buttons["工作区文件与 Git 变更"].waitForExistence(timeout: 30), "Demo chat must render")
        let list = app.chatMessageList
        XCTAssertTrue(list.waitForExistence(timeout: 20), "Message list must exist")
        // Give the auto stream time to start growing the reply.
        Thread.sleep(forTimeInterval: 6)
        attach(app, "streaming-before-drag")

        let jump = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "回到底部")).firstMatch
        let screen = screenWidth(app)
        let band = list.frame
        for _ in 0..<3 where !jump.exists {
            drag(app, from: CGPoint(x: screen * 0.5, y: band.minY + band.height * 0.3), by: CGVector(dx: 0, dy: 260), velocity: XCUIGestureVelocity(500))
        }
        XCTAssertTrue(jump.waitForExistence(timeout: 3), "Dragging up during streaming must leave the bottom (jump-to-bottom shows)")
        Thread.sleep(forTimeInterval: 2.5)
        attach(app, "streaming-after-drag")
        XCTAssertTrue(jump.exists, "While streaming, the page must stay where the reader scrolled, not snap back to the bottom")
    }

    // MARK: - Problem 3: a reply must never stay shifted left after a swipe

    /// A left swipe that is held while the list keeps redrawing, released short of the trigger.
    @MainActor
    func testHeldShortSwipeOnProseSpringsBack() throws {
        try assertProseReturnsAfterSwipe(dx: -40, hold: 1.5, name: "held-short")
    }

    /// A left swipe that turns into a vertical scroll before the finger lifts.
    @MainActor
    func testSwipeTurningIntoVerticalScrollSpringsBack() throws {
        let app = launch()
        let closing = element(app, Marker.closing)
        XCTAssertTrue(closing.waitForExistence(timeout: 15), "The closing paragraph must render")
        bringIntoView(app, closing)
        let baseline = closing.frame.minX
        let screen = screenWidth(app)
        // Left first (engages), then mostly down: the list may take the touch over.
        drag(app, from: CGPoint(x: screen * 0.7, y: closing.frame.midY), by: CGVector(dx: -45, dy: 160), velocity: XCUIGestureVelocity(300))
        if quoteBanner(app).waitForExistence(timeout: 1) { app.buttons["取消引用"].firstMatch.tap() }
        let row = element(app, Marker.closing)
        bringIntoView(app, row)
        attach(app, "after-left-then-down")
        XCTAssertTrue(
            UITestWaits.until(timeout: 3) { row.exists && abs(row.frame.minX - baseline) < 2 },
            "The reply must not stay shifted after a swipe that turned into a scroll (minX \(row.frame.minX), was \(baseline))"
        )
    }

    /// Swipes on the newest reply while a reply streams: the row is redrawn on every token.
    @MainActor
    func testSwipeOnReplyWhileStreamingSpringsBack() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--demo", "--demo-long-history=40", "--reset-read-anchors",
                               "--demo-long-reply", "--demo-autostream=2", "--demo-token-ms=40"]
        app.launch()
        XCTAssertTrue(app.buttons["工作区文件与 Git 变更"].waitForExistence(timeout: 30), "Demo chat must render")
        XCTAssertTrue(app.chatMessageList.waitForExistence(timeout: 20), "Message list must exist")
        Thread.sleep(forTimeInterval: 5)
        let screen = screenWidth(app)
        let band = visibleBand(app)
        let y = band.bottom - 140
        // A text element near the bottom of the list (the streaming reply) to measure its x.
        let probe = app.chatMessageList.descendants(matching: .staticText).allElementsBoundByIndex
            .last { $0.frame.minY < y && $0.frame.maxY > y - 200 && $0.frame.width > 120 }
        let probeLabel = probe?.label ?? ""
        for (dx, hold) in [(-40.0, 1.2), (-70.0, 0.0), (-30.0, 0.6)] {
            drag(app, from: CGPoint(x: screen * 0.7, y: y), by: CGVector(dx: dx, dy: 0), velocity: XCUIGestureVelocity(300), hold: hold)
            if quoteBanner(app).waitForExistence(timeout: 1) { app.buttons["取消引用"].firstMatch.tap() }
        }
        attach(app, "streaming-after-swipes")
        // Every text row in the list must sit at its normal leading inset, not shifted left.
        let texts = app.chatMessageList.descendants(matching: .staticText).allElementsBoundByIndex.filter { $0.frame.width > 120 }
        let shifted = texts.filter { $0.frame.minX < 4 }.map { "\($0.label.prefix(20)) @\(Int($0.frame.minX))" }
        XCTAssertTrue(shifted.isEmpty, "Rows stayed shifted left after swipes during streaming (probe \(probeLabel.prefix(20))): \(shifted)")
    }

    @MainActor
    private func assertProseReturnsAfterSwipe(dx: CGFloat, hold: TimeInterval, name: String) throws {
        let app = launch()
        let closing = element(app, Marker.closing)
        XCTAssertTrue(closing.waitForExistence(timeout: 15), "The closing paragraph must render")
        bringIntoView(app, closing)
        let baseline = closing.frame.minX
        let screen = screenWidth(app)
        drag(app, from: CGPoint(x: screen * 0.7, y: closing.frame.midY), by: CGVector(dx: dx, dy: 0), velocity: XCUIGestureVelocity(250), hold: hold)
        attach(app, "after-\(name)")
        XCTAssertFalse(quoteBanner(app).exists, "A swipe short of the trigger must not quote")
        XCTAssertTrue(
            UITestWaits.until(timeout: 3) { abs(closing.frame.minX - baseline) < 2 },
            "The reply must spring back after a \(name) swipe (minX \(closing.frame.minX), was \(baseline))"
        )
    }

    // MARK: - Helpers

    @MainActor
    private func assertLeftDragOnTableScrollsWithoutQuoting(velocity: XCUIGestureVelocity, label: String) throws {
        let app = launch()
        let firstCell = element(app, Marker.firstCell)
        XCTAssertTrue(firstCell.waitForExistence(timeout: 15), "The wide table must render")
        bringIntoView(app, firstCell)
        let lastHeader = element(app, Marker.lastHeader)
        let screen = screenWidth(app)
        XCTAssertTrue(lastHeader.exists, "The last table column must be in the accessibility tree")
        XCTAssertGreaterThan(lastHeader.frame.minX, screen - 40, "Fixture: the last column must start off screen")
        let lead = element(app, Marker.closing)
        let leadBefore = lead.frame.minX
        let lastBefore = lastHeader.frame.minX
        attach(app, "table-before-\(label)")

        drag(app, from: CGPoint(x: screen * 0.75, y: firstCell.frame.midY), by: CGVector(dx: -220, dy: 0), velocity: velocity)
        attach(app, "table-after-\(label)")

        XCTAssertFalse(quoteBanner(app).waitForExistence(timeout: 2), "Dragging the table left (\(label)) must not quote the reply")
        XCTAssertLessThan(lastHeader.frame.minX, lastBefore - 60, "Dragging the table left (\(label)) must scroll it to later columns")
        XCTAssertTrue(
            UITestWaits.until(timeout: 3) { abs(lead.frame.minX - leadBefore) < 2 },
            "The message row must not stay shifted after the drag (minX \(lead.frame.minX), was \(leadBefore))"
        )
    }

    @MainActor
    private func launch(extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = Self.launchArgs + extra
        app.launch()
        XCTAssertTrue(app.buttons["工作区文件与 Git 变更"].waitForExistence(timeout: 30), "Demo chat must render")
        XCTAssertTrue(app.chatMessageList.waitForExistence(timeout: 20), "Message list must exist")
        // The collection list publishes rows to accessibility when it scrolls; nudge it until the
        // reply's text is readable (a few points on the left margin, then back).
        let closing = element(app, Marker.closing)
        for _ in 0..<4 where !closing.waitForExistence(timeout: 4) {
            drag(app, from: CGPoint(x: 6, y: 400), by: CGVector(dx: 0, dy: 60), velocity: XCUIGestureVelocity(200))
            drag(app, from: CGPoint(x: 6, y: 460), by: CGVector(dx: 0, dy: -80), velocity: XCUIGestureVelocity(200))
        }
        return app
    }

    @MainActor
    private func element(_ app: XCUIApplication, _ text: String) -> XCUIElement {
        app.chatMessageList.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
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
        let navBottom = app.navigationBars.firstMatch.exists ? app.navigationBars.firstMatch.frame.maxY : list.minY
        let input = app.descendants(matching: .any).matching(identifier: "chat-composer-input").firstMatch
        let composerTop = input.exists ? input.frame.minY - 24 : list.maxY
        return (max(list.minY, navBottom) + 20, min(list.maxY, composerTop) - 20)
    }

    /// Scrolls (dragging on the screen's left margin) until `element` sits in the visible band.
    @MainActor
    private func bringIntoView(_ app: XCUIApplication, _ element: XCUIElement) {
        for _ in 0..<6 {
            let band = visibleBand(app)
            let mid = element.frame.midY
            if mid > band.top + 30 && mid < band.bottom - 30 { return }
            let target = (band.top + band.bottom) / 2
            let delta = max(-300, min(300, target - mid))
            drag(app, from: CGPoint(x: 6, y: target - delta / 2), by: CGVector(dx: 0, dy: delta), velocity: XCUIGestureVelocity(300))
            Thread.sleep(forTimeInterval: 0.6)
        }
    }

    @MainActor
    private func returnToBottom(_ app: XCUIApplication) {
        let jump = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "回到底部")).firstMatch
        if jump.exists && jump.isHittable { jump.tap() }
        Thread.sleep(forTimeInterval: 1.0)
    }

    @MainActor
    private func drag(_ app: XCUIApplication, from point: CGPoint, by delta: CGVector, velocity: XCUIGestureVelocity, settle: TimeInterval = 0.8, hold: TimeInterval = 0.05) {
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
