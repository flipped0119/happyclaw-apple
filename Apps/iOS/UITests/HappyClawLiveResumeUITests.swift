import XCTest
import UIKit

/// Coverage for "返回后白屏" on the signed-in resume path.
///
/// A demo app skips the resume refresh, so the existing resume tests never ran the code a
/// signed-in app runs when it comes back: the resume refresh and the WebSocket `connected` sync
/// each reconcile the latest 50-message page. `--demo-live-resume` replays that in demo builds,
/// including one reply that arrived while the app was away.
///
/// Every check requires a message that is actually on screen (`isHittable`), because rows of a
/// stranded list stay in the accessibility tree while the viewport shows blank space.
final class HappyClawLiveResumeUITests: XCTestCase {
    private static let messageScrollID = "chat-message-scroll"
    private static let liveResumeArgs = ["--demo", "--demo-long-history=400", "--reset-read-anchors", "--demo-live-resume"]

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testLiveResumeRefreshKeepsChatVisibleWithAppLock() throws {
        let app = launch(Self.liveResumeArgs + ["--demo-app-lock"])
        assertChatVisible(app, "Before backgrounding")
        for trip in 1...2 {
            backgroundAndResume(app, seconds: 5)
            assertChatVisible(app, "After live resume \(trip)")
            XCTAssertTrue(
                app.scrollViews[Self.messageScrollID].staticTexts["离开期间的回复 \(trip)"].waitForExistence(timeout: 10),
                "The reply that arrived while away must be shown after resume \(trip)"
            )
        }
    }

    @MainActor
    func testBackToListAndReopenAfterLiveResumeKeepsContentVisible() throws {
        let app = launch(Self.liveResumeArgs)
        assertChatVisible(app, "Before navigating")
        let sessionName = app.navigationBars.firstMatch.identifier

        // Back button, scrolled up first so the remembered anchor is not the bottom.
        scrollUp(app)
        let back = app.navigationBars.buttons.element(boundBy: 0)
        XCTAssertTrue(back.waitForExistence(timeout: 10))
        back.tap()
        assertListVisible(app, "After the back button")
        openSession(app, named: sessionName)
        assertChatVisible(app, "After reopening from the list")

        // Edge swipe back, then a background trip while the list is showing.
        let window = app.windows.firstMatch
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: 0.5))
            .press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5)),
                   withVelocity: .fast, thenHoldForDuration: 0)
        assertListVisible(app, "After the edge swipe back")
        backgroundAndResume(app, seconds: 5)
        assertListVisible(app, "After resuming on the list")
        openSession(app, named: sessionName)
        assertChatVisible(app, "After reopening once the app resumed")
        backgroundAndResume(app, seconds: 5)
        assertChatVisible(app, "After resuming in the reopened chat")
    }

    // MARK: - Helpers

    @MainActor
    private func launch(_ args: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = args
        app.launch()
        XCTAssertTrue(app.buttons["工作区文件与 Git 变更"].waitForExistence(timeout: 30), "Demo chat must render")
        return app
    }

    @MainActor
    private func backgroundAndResume(_ app: XCUIApplication, seconds: TimeInterval) {
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: seconds)
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30), "App must return to the foreground")
    }

    @MainActor
    private func scrollUp(_ app: XCUIApplication) {
        let scroll = app.scrollViews[Self.messageScrollID]
        XCTAssertTrue(scroll.waitForExistence(timeout: 10))
        for _ in 0..<4 {
            scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.06, dy: 0.25))
                .press(forDuration: 0.1, thenDragTo: scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.06, dy: 0.85)),
                       withVelocity: .slow, thenHoldForDuration: 0.3)
        }
    }

    @MainActor
    private func openSession(_ app: XCUIApplication, named name: String) {
        let row = app.buttons
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "feed-session-"))
            .matching(NSPredicate(format: "label CONTAINS %@", name))
            .firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10), "Session row \(name) must be listed")
        row.tap()
    }

    @MainActor
    private func assertChatVisible(_ app: XCUIApplication, _ moment: String) {
        let scroll = app.scrollViews[Self.messageScrollID]
        XCTAssertTrue(scroll.waitForExistence(timeout: 15), "\(moment): message list must exist")
        XCTAssertTrue(waitUntil { scroll.staticTexts.allElementsBoundByIndex.contains { $0.isHittable } },
                      "\(moment): at least one message must be on screen")
    }

    @MainActor
    private func assertListVisible(_ app: XCUIApplication, _ moment: String) {
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "feed-session-"))
        XCTAssertTrue(waitUntil { rows.allElementsBoundByIndex.contains { $0.isHittable } },
                      "\(moment): at least one session row must be on screen")
    }

    private func waitUntil(timeout: TimeInterval = 8, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.5)
        } while Date() < deadline
        return false
    }
}
