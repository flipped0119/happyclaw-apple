import XCTest
import UIKit

/// UI regressions for RFC-0001 #121 conversation list redesign:
/// - Single-line top bar: title scope menu and primary action buttons sit on the same row.
/// - Minimal rows + auto-prefetch scrolling to the exhausted footer without tapping a load-more button.
/// - Workspace-scoped pinned section (shown inside a single workspace, absent in "全部").
/// - Search displays the loaded-only scope hint banner.
final class HappyClawSessionPagingUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    private func openConversationList(in app: XCUIApplication) -> XCUIElement {
        if UIDevice.current.userInterfaceIdiom != .pad {
            if !app.collectionViews["sidebar-list"].waitForExistence(timeout: 4) {
                let back = app.waitForChatBackButton(timeout: 8)
                if back.exists {
                    back.tap()
                }
            }
        } else if !app.collectionViews["sidebar-list"].waitForExistence(timeout: 6) {
            // Portrait iPad collapses the split view to the chat; reveal the sidebar.
            let showSidebar = app.navigationBars.buttons.matching(
                NSPredicate(format: "label IN %@", ["显示边栏", "显示侧边栏", "Show Sidebar"])
            ).firstMatch
            if showSidebar.waitForExistence(timeout: 6) {
                showSidebar.tap()
            }
        }
        let feed = app.collectionViews["sidebar-list"]
        XCTAssertTrue(feed.waitForExistence(timeout: 10), "Conversation list must render")
        return feed
    }

    @MainActor
    func testSingleLineTopBarAndExhaustedAutoScroll() throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .pad, "Compact navigation bar geometry test runs on iPhone")

        let app = XCUIApplication.happyClaw()
        app.launchArguments = ["--demo", "--demo-stress"]
        app.launch()

        let feed = openConversationList(in: app)

        // 1. Title scope menu and new-session button stay on a single horizontal bar row.
        let scopeMenu = app.buttons["chat-list-scope-menu"]
        let newSession = app.buttons["chat-list-new-session"]
        XCTAssertTrue(scopeMenu.waitForExistence(timeout: 6), "Top bar must show scope title menu")
        XCTAssertTrue(newSession.waitForExistence(timeout: 6), "Top bar must show new-session button")
        XCTAssertLessThan(
            abs(scopeMenu.frame.midY - newSession.frame.midY),
            12,
            "Title menu (midY=\(scopeMenu.frame.midY)) and new-session button (midY=\(newSession.frame.midY)) must share one bar row"
        )

        // 2. The iOS card feed leads "全部" with the pinned section (pinned conversations first).
        XCTAssertTrue(
            app.descendants(matching: .any)["chat-list-section-0"].waitForExistence(timeout: 4),
            "All-workspaces card feed must lead with the pinned section"
        )

        // 3. Scroll down until the exhausted footer ("共 N 个对话") appears automatically without tapping any button.
        let exhaustedFooter = app.descendants(matching: .any)["chat-list-exhausted-footer"]
        var reachedEnd = exhaustedFooter.exists
        for _ in 0..<24 where !reachedEnd {
            feed.swipeUp(velocity: .fast)
            if exhaustedFooter.waitForExistence(timeout: 0.4) {
                reachedEnd = true
            }
        }
        XCTAssertTrue(reachedEnd, "Scrolling to the bottom must auto-load through to the exhausted count footer")
    }
}
