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
///
/// Since #109 one background trip runs exactly one resync; each trip asserts that through the
/// DEBUG `resume-count` probe. The tests must pass 10 iterations in a row without retries:
/// `-test-iterations 10 -run-tests-until-failure`.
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
            backgroundAndResume(app)
            assertChatVisible(app, "After live resume \(trip)")
            XCTAssertTrue(
                app.scrollViews[Self.messageScrollID].staticTexts["离开期间的回复 \(trip)"].waitForExistence(timeout: 10),
                "The reply that arrived while away must be shown after resume \(trip)"
            )
        }
    }

    /// The pre-#109 shape: two reconciles of the latest page land back to back on resume (the
    /// legacy foreground refresh plus the `connected` sync). The view must survive it too.
    @MainActor
    func testDoubleReconcileOnResumeKeepsChatVisible() throws {
        let app = launch(Self.liveResumeArgs + ["--demo-live-resume-double"])
        assertChatVisible(app, "Before backgrounding")
        for trip in 1...2 {
            backgroundAndResume(app)
            assertChatVisible(app, "After double-reconcile resume \(trip)")
        }
    }

    @MainActor
    func testBackToListAndReopenAfterLiveResumeKeepsContentVisible() throws {
        // On the iPad simulator (seen on CI) the Home press after the sidebar edge swipe never moves the app
        // to the background (XCUIApplication.state stays foreground), so every wait times out and
        // the test costs ~330 s. The resume path itself is covered on iPad by the two tests above.
        // Tracked in #181: remove this skip once the simulator backgrounds the app here again.
        #if targetEnvironment(simulator)
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .pad,
                      "Home press after the sidebar swipe does not background the app on the iPad simulator")
        #endif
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

        // Edge swipe back, then a background trip while the list is showing. A reopened chat
        // animates back to its remembered anchor; UIKit drops an edge swipe that lands during
        // that scroll, so wait for the content to stop moving first.
        assertChatSettled(app, "Before the edge swipe")
        let window = app.windows.firstMatch
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: 0.5))
            .press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5)),
                   withVelocity: .fast, thenHoldForDuration: 0)
        assertListVisible(app, "After the edge swipe back")
        if UIDevice.current.userInterfaceIdiom == .pad {
            // iPad keeps the list as a sidebar beside the chat: the swipe reveals the sidebar
            // and the chat stays on screen next to it.
            assertChatVisible(app, "Beside the sidebar after the edge swipe")
        } else {
            XCTAssertTrue(waitUntil { !app.scrollViews[Self.messageScrollID].exists },
                          "The chat must be gone before the background trip")
        }
        backgroundAndResume(app)
        assertListVisible(app, "After resuming on the list")
        openSession(app, named: sessionName)
        assertChatVisible(app, "After reopening once the app resumed")
        backgroundAndResume(app)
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

    /// Backgrounds the app, waits until the system reports it in the background, dwells, and
    /// brings it back. The trip must add exactly one resync.
    @MainActor
    private func backgroundAndResume(_ app: XCUIApplication, dwell: TimeInterval = 1) {
        let before = resumeCount(app)
        XCUIDevice.shared.press(.home)
        // `XCTWaiter` spins the run loop, which is what delivers `app.state` updates; a
        // `Thread.sleep` poll would never see the app leave the foreground.
        let backgrounded = NSPredicate(
            format: "state == %@ OR state == %@",
            NSNumber(value: XCUIApplication.State.runningBackground.rawValue),
            NSNumber(value: XCUIApplication.State.runningBackgroundSuspended.rawValue)
        )
        let wait = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: backgrounded, object: app)], timeout: 30)
        XCTAssertEqual(wait, .completed, "App must reach the background (state rawValue=\(app.state.rawValue))")
        Thread.sleep(forTimeInterval: dwell)
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30), "App must return to the foreground")
        XCTAssertTrue(waitUntil { resumeCount(app) == before + 1 }, "One background trip must run exactly one resync")
        Thread.sleep(forTimeInterval: 2.5) // past the resync debounce: a second pull would show here
        XCTAssertEqual(resumeCount(app), before + 1, "One background trip must not run a second resync")
    }

    @MainActor
    private func resumeCount(_ app: XCUIApplication) -> Int {
        let probe = app.descendants(matching: .any)["resume-count"]
        XCTAssertTrue(probe.waitForExistence(timeout: 10), "DEBUG resume-count probe must exist")
        return Int(probe.value as? String ?? "") ?? -1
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
        XCTAssertTrue(waitUntil { row.isHittable }, "Session row \(name) must be on screen before tapping")
        row.tap()
    }

    @MainActor
    private func assertChatVisible(_ app: XCUIApplication, _ moment: String) {
        let scroll = app.scrollViews[Self.messageScrollID]
        XCTAssertTrue(scroll.waitForExistence(timeout: 15), "\(moment): message list must exist")
        XCTAssertTrue(waitUntil { scroll.staticTexts.allElementsBoundByIndex.contains { $0.isHittable } },
                      "\(moment): at least one message must be on screen")
    }

    /// The message list is not scrolling: the on-screen messages keep the same frames across two
    /// snapshots half a second apart.
    @MainActor
    private func assertChatSettled(_ app: XCUIApplication, _ moment: String) {
        let scroll = app.scrollViews[Self.messageScrollID]
        func visibleFrames() -> [CGRect] {
            scroll.staticTexts.allElementsBoundByIndex.filter(\.isHittable).prefix(6).map(\.frame)
        }
        var previous = visibleFrames()
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertTrue(waitUntil(timeout: 15) {
            let current = visibleFrames()
            defer { previous = current }
            return !current.isEmpty && current == previous
        }, "\(moment): the message list must stop scrolling")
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
