import XCTest
import UIKit

/// Scroll-performance measurements on large demo datasets (`--demo --demo-stress`:
/// 360 rich messages in the active chat, 150 rows in the conversation feed).
///
/// These are opt-in because each run takes minutes. Enable with the test runner env:
/// `TEST_RUNNER_HAPPYCLAW_PERF=1 xcodebuild test ... -only-testing:HappyClawUITests/HappyClawScrollPerformanceUITests`
/// Results print as `measured [...]` lines. The simulator does not report hitch metrics, so the
/// app's CPU work (instructions retired is the steadiest) and the wall clock (XCUITest waits for
/// the app to go idle after each swipe) are the main-thread cost proxies there; real devices also
/// record the scroll-deceleration signpost, which reports `Hitch Time Ratio`.
final class HappyClawScrollPerformanceUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["HAPPYCLAW_PERF"] == "1",
            "Scroll performance suite is opt-in (TEST_RUNNER_HAPPYCLAW_PERF=1)"
        )
    }

    @MainActor
    private func launchStressApp() -> XCUIApplication {
        let app = XCUIApplication.happyClaw()
        app.launchArguments = ["--demo", "--demo-stress"]
        app.launch()
        return app
    }

    private func measureScroll(
        app: XCUIApplication,
        in element: XCUIElement,
        forward: (XCUIElement) -> Void,
        backward: (XCUIElement) -> Void
    ) {
        let options = XCTMeasureOptions()
        options.invocationOptions = [.manuallyStop]
        options.iterationCount = 5
        var metrics: [XCTMetric] = [XCTClockMetric(), XCTCPUMetric(application: app)]
        #if !targetEnvironment(simulator)
        // Hitch metrics only exist on devices. On the simulator the signpost is pure scroll physics
        // and is sometimes missing from an iteration, which makes XCTest drop that iteration.
        metrics.insert(XCTOSSignpostMetric.scrollDecelerationMetric, at: 0)
        #endif
        measure(metrics: metrics, options: options) {
            for _ in 0..<4 { forward(element) }
            stopMeasuring()
            for _ in 0..<4 { backward(element) }
        }
    }

    @MainActor
    func testChatHistoryScrollPerformance() throws {
        let app = launchStressApp()
        let scroll = app.chatMessageList
        XCTAssertTrue(scroll.waitForExistence(timeout: 15), "Chat message scroll view must render")
        measureScroll(
            app: app,
            in: scroll,
            forward: { $0.swipeDown(velocity: .fast) },
            backward: { $0.swipeUp(velocity: .fast) }
        )
    }

    @MainActor
    func testConversationFeedScrollPerformance() throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .pad, "Feed list measurement uses the compact iPhone shell")
        let app = launchStressApp()
        let back = app.navigationBars.buttons.element(boundBy: 0)
        XCTAssertTrue(back.waitForExistence(timeout: 15), "Chat detail must render before returning to the feed")
        back.tap()
        let feed = app.collectionViews["sidebar-list"]
        XCTAssertTrue(feed.waitForExistence(timeout: 8), "Conversation feed list must render")
        // Expand local paging so the feed holds every stress session.
        for _ in 0..<8 {
            feed.swipeUp(velocity: .fast)
        }
        for _ in 0..<8 {
            feed.swipeDown(velocity: .fast)
        }
        measureScroll(
            app: app,
            in: feed,
            forward: { $0.swipeUp(velocity: .fast) },
            backward: { $0.swipeDown(velocity: .fast) }
        )
    }

    /// Tap on a long conversation in the feed → its newest messages are on screen.
    /// The stress session holds 360 rich messages (long CJK markdown, code blocks, tables).
    /// Each iteration returns to the feed first, so the measured span is tap → first visible page.
    @MainActor
    func testOpenLongSessionFromFeed() throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .pad, "Uses the compact iPhone push navigation")
        let app = launchStressApp()
        let back = app.navigationBars.buttons.element(boundBy: 0)
        XCTAssertTrue(back.waitForExistence(timeout: 15), "Chat detail must render before returning to the feed")
        let newest = app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "第 358 条")).firstMatch
        XCTAssertTrue(newest.waitForExistence(timeout: 15), "Newest stress message must render")
        back.tap()
        let feed = app.collectionViews["sidebar-list"]
        XCTAssertTrue(feed.waitForExistence(timeout: 8), "Conversation feed list must render")
        let row = feed.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "压测会话 0-0")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 8), "Stress session row must exist")

        let options = XCTMeasureOptions()
        options.invocationOptions = [.manuallyStop]
        options.iterationCount = 8
        measure(metrics: [XCTClockMetric(), XCTCPUMetric(application: app)], options: options) {
            row.tap()
            XCTAssertTrue(newest.waitForExistence(timeout: 10), "Newest message must be visible after opening")
            stopMeasuring()
            app.navigationBars.buttons.element(boundBy: 0).tap()
            XCTAssertTrue(row.waitForExistence(timeout: 8), "Feed must come back")
        }
    }

    /// The build 229 freeze scenario end to end: a 1,500-message rich history (20k-character
    /// replies, 300-line code blocks, tables, CJK, attachments, long traces), a long reply
    /// streaming at token rate with tool calls, flings both ways while it streams, a trip to
    /// the background and back, and a switch to another long session. Each step must finish
    /// within its wait: a frozen main thread fails the wait instead of passing slowly.
    @MainActor
    func testRichStressStreamingFlingBackgroundAndSwitch() throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .pad, "Uses the compact iPhone push navigation")
        let app = XCUIApplication.happyClaw()
        app.launchArguments = [
            "--demo", "--demo-stress-rich", "--demo-stress-count=1500",
            "--demo-autostream=3", "--demo-token-ms=20",
        ]
        app.launch()
        let scroll = app.chatMessageList
        XCTAssertTrue(scroll.waitForExistence(timeout: 20), "Long rich session must open")

        let started = Date()
        for _ in 0..<6 {
            scroll.swipeDown(velocity: .fast)
            scroll.swipeDown(velocity: .fast)
            scroll.swipeUp(velocity: .fast)
        }
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(scroll.waitForExistence(timeout: 10), "Chat must come back from the background")
        for _ in 0..<4 { scroll.swipeUp(velocity: .fast) }

        let back = app.navigationBars.buttons.element(boundBy: 0)
        XCTAssertTrue(back.waitForExistence(timeout: 10))
        back.tap()
        let feed = app.collectionViews["sidebar-list"]
        XCTAssertTrue(feed.waitForExistence(timeout: 10), "Conversation feed must render")
        let sibling = feed.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "压测会话 0-1")).firstMatch
        XCTAssertTrue(sibling.waitForExistence(timeout: 10), "Second stress session must exist")
        sibling.tap()
        XCTAssertTrue(scroll.waitForExistence(timeout: 10), "Second long session must open")
        for _ in 0..<4 {
            scroll.swipeDown(velocity: .fast)
            scroll.swipeUp(velocity: .fast)
        }
        print("measured [rich stress scenario] \(Int(Date().timeIntervalSince(started) * 1000)) ms")
    }
}
