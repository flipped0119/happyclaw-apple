import XCTest
import UIKit

/// Regression: after the app went to the background and came back to the foreground, the chat
/// page showed an empty message area until the user scrolled by hand.
///
/// Each test leaves through the real home button (on the simulator, the Settings fallback in
/// `UITestWaits.sendToBackground` when a Home press is ignored, #209), comes back with `activate()`, and requires a
/// message that is actually on screen (`isHittable`). `exists` is not enough: rows of a stranded
/// list stay in the accessibility tree while the viewport shows blank space.
///
/// `--demo-long-history=N` seeds a history longer than one screen where the build supports it;
/// builds without it ignore the argument and the test still checks the two seeded demo messages.
final class HappyClawChatResumeUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testChatHasVisibleMessagesAfterShortBackgroundTrip() throws {
        let app = launchDemoChat()
        assertChatHasVisibleMessage(app, "Before backgrounding")
        backgroundAndResume(app, seconds: 5)
        assertChatHasVisibleMessage(app, "After a 5s background trip")
    }

    @MainActor
    func testChatHasVisibleMessagesAfterRepeatedLongerTrips() throws {
        let app = launchDemoChat()
        backgroundAndResume(app, seconds: 30)
        assertChatHasVisibleMessage(app, "After a 30s background trip")
        backgroundAndResume(app, seconds: 5)
        assertChatHasVisibleMessage(app, "After a second background trip")
    }

    // MARK: - Helpers

    @MainActor
    private func launchDemoChat() -> XCUIApplication {
        let app = XCUIApplication.happyClaw()
        app.launchArguments = ["--demo", "--demo-long-history=400"]
        app.launch()
        XCTAssertTrue(
            app.buttons["工作区文件与 Git 变更"].waitForExistence(timeout: 30),
            "Demo chat must render before the background trip"
        )
        return app
    }

    @MainActor
    private func backgroundAndResume(_ app: XCUIApplication, seconds: TimeInterval) {
        XCTAssertTrue(UITestWaits.sendToBackground(app), "App must reach the background")
        Thread.sleep(forTimeInterval: seconds) // the dwell under test, not a wait
        app.activate()
        XCTAssertTrue(
            app.wait(for: .runningForeground, timeout: 30),
            "App must return to the foreground after \(Int(seconds))s in the background"
        )
    }

    @MainActor
    private func assertChatHasVisibleMessage(_ app: XCUIApplication, _ context: String) {
        XCTAssertTrue(
            app.buttons["工作区文件与 Git 变更"].waitForExistence(timeout: 20),
            "\(context): chat toolbar must be rendered"
        )
        let scroll = app.chatMessageList
        XCTAssertTrue(scroll.waitForExistence(timeout: 20), "\(context): message list must exist")

        // The list re-settles one main-loop hop after resume plus a short retry, so poll.
        let deadline = Date().addingTimeInterval(20)
        var hasVisibleMessage = false
        repeat {
            hasVisibleMessage = scroll.staticTexts.allElementsBoundByIndex.contains { $0.isHittable }
            if hasVisibleMessage { break }
            Thread.sleep(forTimeInterval: 0.5)
        } while Date() < deadline

        XCTAssertTrue(hasVisibleMessage, "\(context): the message list is blank")
    }
}
