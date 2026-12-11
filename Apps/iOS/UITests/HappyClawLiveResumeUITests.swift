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

    /// Backgrounds the app, waits until the system reports it in the background, dwells, and
    /// brings it back. The trip must add exactly one resync.
    @MainActor
    private func backgroundAndResume(_ app: XCUIApplication, afterSidebarNavigation: Bool = false, dwell: TimeInterval = 1) {
        let before = resumeCount(app)
        XCTAssertTrue(sendToBackground(app, afterSidebarNavigation: afterSidebarNavigation),
                      "App must reach the background (state rawValue=\(app.state.rawValue))")
        Thread.sleep(forTimeInterval: dwell)
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30), "App must return to the foreground")
        XCTAssertTrue(waitUntil { resumeCount(app) == before + 1 }, "One background trip must run exactly one resync")
        Thread.sleep(forTimeInterval: 2.5) // past the resync debounce: a second pull would show here
        XCTAssertEqual(resumeCount(app), before + 1, "One background trip must not run a second resync")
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

    /// 至少半秒内可见消息的抽样位置不变，才发送边缘手势。
    @MainActor
    private func assertChatSettled(_ app: XCUIApplication, _ moment: String) {
        let scroll = app.scrollViews[Self.messageScrollID]
        let clock = ContinuousClock()
        var previous: [CGRect] = []
        var stableSince: ContinuousClock.Instant?

        XCTAssertTrue(waitUntil(timeout: 15) {
            var frames: [CGRect] = []
            // isHittable 是 XCTest 查询；收齐样本后停止，不遍历剩余的长会话消息。
            for text in scroll.staticTexts.allElementsBoundByIndex where text.isHittable {
                frames.append(text.frame)
                if frames.count == 6 { break }
            }
            guard !frames.isEmpty else {
                previous = []
                stableSince = nil
                return false
            }

            let sampledAt = clock.now
            guard frames == previous, let start = stableSince else {
                previous = frames
                stableSince = sampledAt
                return false
            }
            return start.duration(to: sampledAt) >= .milliseconds(500)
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
