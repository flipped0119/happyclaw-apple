import XCTest
import UIKit

/// Regression suite for the background→foreground blank screen (TestFlight 0.4.0 build 64/65).
///
/// While the app sits in the background the system reclaims the off-screen rows of the message
/// `LazyVStack`. On resume `ScrollView` restores the `contentOffset` captured before
/// backgrounding, but the recycled rows have not been laid out again yet, so the restored offset
/// can exceed the temporarily collapsed content size and the viewport ends up stranded in blank
/// offset space. `onAppear` does not fire again on resume, so nothing used to re-anchor it and
/// the message area stayed blank until the user scrolled by hand.
///
/// Every test here backgrounds via the real home button and resumes with `activate()`, then
/// asserts the chat actually has *hittable* content — `exists` alone is not enough, because the
/// recycled rows stay in the accessibility tree while being scrolled off into blank space.
///
/// `--demo-long-history=N` (introduced in #39) seeds a history longer than one screen, which is
/// what makes row reclamation — and therefore the original blank screen — reproducible. Until
/// that lands the argument is ignored and these tests still guard the weaker invariant that the
/// conversation is visible after a resume.
final class HappyClawBackgroundResumeUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    // MARK: - Helpers

    @MainActor
    private func launchDemoChat() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--demo", "--demo-long-history=400"]
        app.launch()
        XCTAssertTrue(
            app.buttons["工作区文件与 Git 变更"].waitForExistence(timeout: 30),
            "Demo chat detail must render before the background trip"
        )
        return app
    }

    @MainActor
    private func backgroundAndResume(_ app: XCUIApplication, seconds: TimeInterval) {
        XCUIDevice.shared.press(.home)
        // The test genuinely has to spend this long out of process: short `.inactive`-style trips
        // keep the rows alive, only a real background stay reclaims them.
        Thread.sleep(forTimeInterval: seconds)
        app.activate()
        XCTAssertTrue(
            app.wait(for: .runningForeground, timeout: 30),
            "App must return to the foreground after \(Int(seconds))s in the background"
        )
    }

    /// Asserts the chat is not blank: the shell is alive AND at least one message bubble is
    /// actually on screen and hittable.
    @MainActor
    private func assertChatIsNotBlank(_ app: XCUIApplication, _ context: String) {
        XCTAssertTrue(
            app.buttons["工作区文件与 Git 变更"].waitForExistence(timeout: 20),
            "\(context): chat toolbar must still be rendered"
        )

        let scroll = app.scrollViews.firstMatch
        XCTAssertTrue(scroll.waitForExistence(timeout: 20), "\(context): message scroll view must exist")

        // Re-settling happens one main-loop hop after resume plus an 80ms retry, so poll briefly
        // instead of sampling a single frame.
        var hasVisibleMessage = false
        let deadline = Date().addingTimeInterval(20)
        repeat {
            hasVisibleMessage = scroll.staticTexts.allElementsBoundByIndex.contains { $0.isHittable }
            if hasVisibleMessage { break }
            Thread.sleep(forTimeInterval: 0.5)
        } while Date() < deadline

        XCTAssertTrue(
            hasVisibleMessage,
            "\(context): message area is blank — no message bubble is on screen after resuming"
        )
    }

    // MARK: - Tests

    /// A brief trip out and back: the common "check a notification" case.
    @MainActor
    func testChatIsNotBlankAfterShortBackgroundTrip() throws {
        let app = launchDemoChat()
        backgroundAndResume(app, seconds: 5)
        assertChatIsNotBlank(app, "After a 5s background trip")
    }

    /// The user-reported case: a long stay in the background, where iOS has had time to reclaim
    /// the off-screen rows and to drop the app's render surface.
    @MainActor
    func testChatIsNotBlankAfterLongBackgroundTrip() throws {
        let app = launchDemoChat()
        backgroundAndResume(app, seconds: 65)
        assertChatIsNotBlank(app, "After a 65s background trip")
    }

    /// Two trips in a row must keep working — the re-settle must not be a one-shot.
    @MainActor
    func testChatIsNotBlankAfterRepeatedBackgroundTrips() throws {
        let app = launchDemoChat()
        backgroundAndResume(app, seconds: 5)
        assertChatIsNotBlank(app, "After the first background trip")
        backgroundAndResume(app, seconds: 20)
        assertChatIsNotBlank(app, "After the second background trip")
    }

    /// Parked on the workspace/session list rather than inside a conversation.
    @MainActor
    func testSessionListIsNotBlankAfterBackgroundTrip() throws {
        try XCTSkipIf(
            UIDevice.current.userInterfaceIdiom == .pad,
            "The pushed list→detail stack only exists on compact iPhone; iPad keeps both columns"
        )

        let app = launchDemoChat()

        let backButton = app.navigationBars.buttons.element(boundBy: 0)
        XCTAssertTrue(backButton.waitForExistence(timeout: 10), "Back button must exist on the pushed chat detail")
        backButton.tap()
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 15), "Session list must render before backgrounding")
        XCTAssertTrue(app.cells.firstMatch.waitForExistence(timeout: 15), "Session list must have cells before backgrounding")

        backgroundAndResume(app, seconds: 65)

        XCTAssertTrue(
            app.tabBars.firstMatch.waitForExistence(timeout: 20),
            "After resuming on the list: tab bar must still be rendered"
        )
        let visibleCell = app.cells.allElementsBoundByIndex.contains { $0.isHittable }
        XCTAssertTrue(visibleCell, "After resuming on the list: no session row is on screen")
    }
}
