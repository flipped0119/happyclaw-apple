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
/// Single-resync-per-trip and post-debounce quiescence (#109) are covered deterministically in
/// `AppResumeControllerTests`; this UI suite verifies real viewport rendering across live resume.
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
        let phaseProbe = app.descendants(matching: .any).matching(identifier: "resume-phase").firstMatch
        for trip in 1...2 {
            let countBefore = resumeCount(app)
            backgroundAndResume(app)
            XCTAssertTrue(
                app.scrollViews[Self.messageScrollID].staticTexts["离开期间的回复 \(trip)"].waitForExistence(timeout: 10),
                "First reconcile reply must arrive on double-reconcile resume \(trip)"
            )
            // The resync of this trip must have started; otherwise `live` below could be the phase
            // left over from before backgrounding and would prove nothing.
            XCTAssertTrue(
                waitUntil(timeout: 15) { resumeCount(app) > countBefore },
                "Resume \(trip) must start a resync (resume-count above \(countBefore))"
            )
            // `resume-phase` stays `syncing` across pull #1, the 200ms gap, and pull #2 before settling to `live`.
            XCTAssertTrue(
                waitUntil(timeout: 15) { phaseProbe.exists && (phaseProbe.value as? String) == "live" },
                "Both double-reconcile pulls must finish and settle resume-phase to live on trip \(trip)"
            )
            assertChatSettled(app, "After double-reconcile resume \(trip)")
            assertChatVisible(app, "After double-reconcile resume \(trip)")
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
        backgroundAndResume(app, afterSidebarNavigation: true)
        assertListVisible(app, "After resuming on the list")
        openSession(app, named: sessionName)
        assertChatVisible(app, "After reopening once the app resumed")
        backgroundAndResume(app, afterSidebarNavigation: true)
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

    /// Backgrounds the app, waits until the system reports it in the background, dwells, brings it
    /// back, and waits until the real scene-phase change started a resync. Exactly one resync per
    /// trip and post-debounce quiescence (#109) are verified deterministically in
    /// `AppResumeControllerTests`; here only "at least one" is checked, so no debounce sleep.
    @MainActor
    private func backgroundAndResume(_ app: XCUIApplication, afterSidebarNavigation: Bool = false, dwell: TimeInterval = 1) {
        let before = resumeCount(app)
        XCTAssertTrue(sendToBackground(app, afterSidebarNavigation: afterSidebarNavigation),
                      "App must reach the background (state rawValue=\(app.state.rawValue))")
        Thread.sleep(forTimeInterval: dwell)
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30), "App must return to the foreground")
        XCTAssertTrue(waitUntil(timeout: 15) { resumeCount(app) > before },
                      "Returning to the foreground must start a resync (resume-count above \(before))")
    }

    @MainActor
    private func resumeCount(_ app: XCUIApplication) -> Int {
        // Reading `.value` of a missing element records a failure in XCUITest; while the tree is
        // rebuilt right after activation the probe may briefly be absent, so poll it as 0.
        let probe = app.descendants(matching: .any).matching(identifier: "resume-count").firstMatch
        guard probe.exists else { return 0 }
        return Int((probe.value as? String) ?? "") ?? 0
    }

    @MainActor
    private func sendToBackground(_ app: XCUIApplication, afterSidebarNavigation: Bool) -> Bool {
        #if targetEnvironment(simulator)
        if afterSidebarNavigation, UIDevice.current.userInterfaceIdiom == .pad {
            // #181：旧版 CI 在重开会话后的第二次 Home 按键也会卡在前台。
            // 这个场景的两次往返都切到「设置」，不终止被测 App，也不修改系统设置。
            XCUIApplication(bundleIdentifier: "com.apple.Preferences").activate()
            return UITestWaits.waitForBackground(app)
        }
        #endif
        return UITestWaits.sendToBackground(app)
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

    @MainActor
    private func waitUntil(timeout: TimeInterval = 8, _ condition: () -> Bool) -> Bool {
        UITestWaits.until(timeout: timeout, condition)
    }
}
