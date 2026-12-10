import XCTest
import UIKit

/// Regression: with App Lock on, returning from the background showed a blank chat after
/// unlocking. The list was recovered while the lock covered it and never again afterwards.
///
/// `--demo-app-lock` (debug builds) starts with App Lock enabled and a stub authenticator that
/// approves after a short delay; `--demo-app-lock=fail` rejects. Each trip leaves through the real
/// home button and requires a message that is actually on screen (`isHittable`).
final class HappyClawAppLockUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testChatHasVisibleMessagesAfterUnlockingFromBackground() throws {
        let app = launchDemoChat(lockArgument: "--demo-app-lock")
        assertChatHasVisibleMessage(app, "After the launch unlock")
        backgroundAndResume(app, seconds: 5)
        assertChatHasVisibleMessage(app, "After unlocking a 5s background trip")
        backgroundAndResume(app, seconds: 5)
        assertChatHasVisibleMessage(app, "After unlocking a second background trip")
    }

    /// Issue #84: the iPad blank screen came back only after several unlocks in a row, so one
    /// or two trips are not enough. Ten unlocks, each must show messages, with a screenshot kept.
    @MainActor
    func testTenConsecutiveUnlocksKeepVisibleMessages() throws {
        let app = launchDemoChat(lockArgument: "--demo-app-lock")
        assertChatHasVisibleMessage(app, "After the launch unlock")
        for round in 1...10 {
            backgroundAndResume(app, seconds: 2)
            assertChatHasVisibleMessage(app, "After unlock \(round) of 10")
            // The accessibility tree stays complete while the window shows only its background
            // (#84), so check the pixels of the app window too.
            let screenshot = app.windows.firstMatch.screenshot()
            let shot = XCTAttachment(screenshot: screenshot)
            shot.name = "unlock-\(round)"
            shot.lifetime = .keepAlways
            add(shot)
            XCTAssertFalse(
                HappyClawSceneRebuildUITests.isBlank(screenshot.image),
                "After unlock \(round) of 10: the window must draw content, not a blank canvas"
            )
        }
    }

    @MainActor
    func testReaderInOlderHistoryKeepsVisibleMessagesAfterUnlock() throws {
        let app = launchDemoChat(lockArgument: "--demo-app-lock")
        assertChatHasVisibleMessage(app, "Before scrolling up")
        // The message list by identifier: on iPad the session sidebar is the first scroll view.
        let scroll = app.scrollViews[Self.messageScrollID]
        XCTAssertTrue(scroll.waitForExistence(timeout: 20), "The message list must exist")
        // Drag along the left edge instead of calling `swipeDown()`: on iPad a center swipe
        // lands on a code block whose horizontal scroll view swallows the gesture.
        let jumpButton = app.buttons["快速回到底部最新消息"]
        var attemptDiagnostics: [String] = []
        for attempt in 1...6 {
            let start = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.06, dy: 0.25))
            let end = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.06, dy: 0.85))
            start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.3)
            let visibleSample = scroll.staticTexts.allElementsBoundByIndex
                .prefix(8)
                .filter { $0.exists && $0.isHittable }
                .prefix(2)
                .map { String($0.label.prefix(24)) }
                .joined(separator: " | ")
            attemptDiagnostics.append("try#\(attempt)[jump=\(jumpButton.exists), sample=\"\(visibleSample)\"]")
            if jumpButton.exists { break }
        }
        XCTAssertTrue(
            jumpButton.waitForExistence(timeout: 10),
            "Scrolling into older history must offer the jump-to-bottom button (attempts: \(attemptDiagnostics.joined(separator: "; ")))"
        )

        backgroundAndResume(app, seconds: 5)
        assertChatHasVisibleMessage(app, "After unlocking while reading older history")
        XCTAssertTrue(
            app.buttons["快速回到底部最新消息"].waitForExistence(timeout: 10),
            "A reader in older history must stay there after unlocking"
        )
    }

    @MainActor
    func testRejectedAuthenticationKeepsChatHidden() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--demo", "--demo-app-lock=fail"]
        app.launch()
        XCTAssertTrue(
            app.staticTexts["HappyClaw 已锁定"].waitForExistence(timeout: 30),
            "The lock screen must be shown"
        )
        XCTAssertTrue(
            app.staticTexts["验证未通过，请重试"].waitForExistence(timeout: 10),
            "A rejected authentication must say so"
        )
        // Messages are hidden from accessibility while locked. Bar items are drawn by UIKit
        // outside the hidden subtree and still show up in XCUITest's snapshot, so for them the
        // check is that the lock covers them (VoiceOver skips them: the lock is modal).
        // Ask whether the list exists before reading its children: a query for descendants of an
        // element that is not in the tree at all says nothing about what the lock hides.
        let scroll = app.scrollViews[Self.messageScrollID]
        let exposedMessages = scroll.exists
            ? scroll.staticTexts.allElementsBoundByIndex.filter { $0.exists && $0.isHittable }.count
            : 0
        XCTAssertEqual(exposedMessages, 0, "Locked chat messages must be hidden from accessibility")
        // The gate disables everything behind it, and SwiftUI carries that into toolbar items.
        let toolbarButton = app.buttons["工作区文件与 Git 变更"]
        XCTAssertFalse(
            toolbarButton.exists && toolbarButton.isEnabled && toolbarButton.isHittable,
            "Locked chat controls must be disabled or covered by the lock"
        )
    }

    // MARK: - Helpers

    private static let messageScrollID = "chat-message-scroll"

    @MainActor
    private func launchDemoChat(lockArgument: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--demo", "--demo-long-history=400", "--reset-read-anchors", lockArgument]
        app.launch()
        XCTAssertTrue(
            app.buttons["工作区文件与 Git 变更"].waitForExistence(timeout: 30),
            "Demo chat must render once the launch unlock succeeds"
        )
        return app
    }

    @MainActor
    private func backgroundAndResume(_ app: XCUIApplication, seconds: TimeInterval) {
        XCTAssertTrue(UITestWaits.sendToBackground(app), "App must reach the background")
        Thread.sleep(forTimeInterval: seconds) // the dwell under test, not a wait
        app.activate()
        XCTAssertTrue(
            app.wait(for: .runningForeground, timeout: 15),
            "App must return to the foreground after \(Int(seconds))s in the background"
        )
    }

    @MainActor
    private func assertChatHasVisibleMessage(_ app: XCUIApplication, _ context: String) {
        XCTAssertTrue(
            app.buttons["工作区文件与 Git 变更"].waitForExistence(timeout: 20),
            "\(context): chat toolbar must be rendered (App Lock must have unlocked)"
        )
        let scroll = app.scrollViews[Self.messageScrollID]
        XCTAssertTrue(scroll.waitForExistence(timeout: 20), "\(context): message list must exist")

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
