import XCTest
import UIKit

/// Minimal real-`ScrollView` UI wiring check for chat history scrolling and "回到底部".
///
/// The stateful reading-anchor recording, restoration across session switches / background trips /
/// cold starts, staying-at-bottom suppression, mid-restore jump-to-bottom retry cancellation, and
/// App Lock deferred older-history recovery are covered deterministically in
/// `ChatScrollRestoreStateTests` (`HappyClawFeaturesTests`) and `ChatScrollControllerTests`.
final class HappyClawScrollRestoreUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    private func messageScroll(_ app: XCUIApplication) -> XCUIElement {
        app.scrollViews["chat-message-scroll"]
    }

    @MainActor
    private func jumpToBottomButton(_ app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "回到底部")).firstMatch
    }

    @MainActor
    private func messageRows(_ app: XCUIApplication) -> [XCUIElement] {
        messageScroll(app)
            .descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "chat-message-"))
            .allElementsBoundByIndex
    }

    @MainActor
    private func visibleBand(_ app: XCUIApplication) -> (top: CGFloat, bottom: CGFloat)? {
        guard let scrollSnap = try? messageScroll(app).snapshot(), !scrollSnap.frame.isEmpty else {
            return nil
        }
        let frame = scrollSnap.frame
        let navMaxY = (try? app.navigationBars.firstMatch.snapshot().frame.maxY) ?? frame.minY
        let top = max(frame.minY, navMaxY)
        guard frame.maxY > top else { return nil }
        return (top, frame.maxY)
    }

    @MainActor
    private func settledNewestRowId(_ app: XCUIApplication) -> String? {
        _ = messageRows(app).first?.waitForExistence(timeout: 20)
        var previous: String?
        let settled = UITestWaits.until(timeout: 15, interval: 0.35) {
            let current = messageRows(app).last?.identifier
            defer { previous = current }
            return current != nil && current == previous
        }
        return settled ? previous : nil
    }

    @MainActor
    func testScrollingIntoHistoryShowsJumpToBottomAndTappingReturnsToNewestMessage() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--demo", "--demo-long-history=400", "--reset-read-anchors"]
        app.launch()
        XCTAssertTrue(
            app.buttons["工作区文件与 Git 变更"].waitForExistence(timeout: 30),
            "Demo chat detail must render"
        )

        let scroll = messageScroll(app)
        XCTAssertTrue(scroll.waitForExistence(timeout: 20), "Message scroll view must exist")
        let newestId = try XCTUnwrap(settledNewestRowId(app), "Demo conversation must render messages")
        let jumpButton = jumpToBottomButton(app)

        // Drag along the left edge so horizontal code-block scroll views do not swallow the gesture.
        for _ in 0..<6 where !jumpButton.exists {
            let start = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.06, dy: 0.25))
            let end = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.06, dy: 0.85))
            start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.25)
        }
        XCTAssertTrue(
            jumpButton.waitForExistence(timeout: 10),
            "Scrolling into older history must expose the jump-to-bottom button"
        )

        jumpButton.tap()
        let newestRow = scroll
            .descendants(matching: .any)
            .matching(identifier: newestId)
            .firstMatch

        XCTAssertTrue(
            UITestWaits.until(timeout: 12, interval: 0.2) {
                guard !jumpButton.exists,
                      let band = visibleBand(app),
                      let snap = try? newestRow.snapshot(),
                      !snap.frame.isEmpty
                else { return false }
                return snap.frame.maxY > band.top && snap.frame.minY < band.bottom
            },
            "Tapping jump-to-bottom must bring the newest message back into the visible band and hide the button"
        )
    }
}
