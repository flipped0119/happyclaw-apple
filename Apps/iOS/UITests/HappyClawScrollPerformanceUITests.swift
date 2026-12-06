import XCTest
import UIKit

/// Scroll-performance measurements on large demo datasets (`--demo --demo-stress`:
/// 240 rich messages in the active chat, 150 rows in the conversation feed).
///
/// These are opt-in because each run takes minutes. Enable with the test runner env:
/// `TEST_RUNNER_HAPPYCLAW_PERF=1 xcodebuild test ... -only-testing:HappyClawUITests/HappyClawScrollPerformanceUITests`
/// Results print as `Hitch Time Ratio (Scroll_DragAndDeceleration)` / `Clock Monotonic Time` lines.
final class HappyClawScrollPerformanceUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["HAPPYCLAW_PERF"] == "1",
            "Scroll performance suite is opt-in (TEST_RUNNER_HAPPYCLAW_PERF=1)"
        )
    }

    private func launchStressApp() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--demo", "--demo-stress"]
        app.launch()
        return app
    }

    private func measureScroll(
        in element: XCUIElement,
        forward: (XCUIElement) -> Void,
        backward: (XCUIElement) -> Void
    ) {
        let options = XCTMeasureOptions()
        options.invocationOptions = [.manuallyStop]
        options.iterationCount = 5
        measure(metrics: [XCTOSSignpostMetric.scrollDecelerationMetric, XCTClockMetric()], options: options) {
            for _ in 0..<4 { forward(element) }
            stopMeasuring()
            for _ in 0..<4 { backward(element) }
        }
    }

    @MainActor
    func testChatHistoryScrollPerformance() throws {
        let app = launchStressApp()
        let scroll = app.scrollViews["chat-message-scroll"]
        XCTAssertTrue(scroll.waitForExistence(timeout: 15), "Chat message scroll view must render")
        measureScroll(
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
            in: feed,
            forward: { $0.swipeUp(velocity: .fast) },
            backward: { $0.swipeDown(velocity: .fast) }
        )
    }
}
