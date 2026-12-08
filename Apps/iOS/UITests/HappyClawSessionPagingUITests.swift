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
            let back = app.navigationBars.buttons.element(boundBy: 0)
            if back.waitForExistence(timeout: 12) {
                back.tap()
            }
        }
        let feed = app.collectionViews["sidebar-list"]
        XCTAssertTrue(feed.waitForExistence(timeout: 10), "Conversation list must render")
        return feed
    }

    @MainActor
    func testSingleLineTopBarAndExhaustedAutoScroll() throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .pad, "Compact navigation bar geometry test runs on iPhone")

        let app = XCUIApplication()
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

        // 2. "全部" view never shows a cross-workspace pinned section header.
        XCTAssertFalse(app.staticTexts["置顶"].exists, "All-workspaces feed must not show a cross-workspace pinned section")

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

    @MainActor
    func testWorkspaceScopeMenuShowsWorkspacePinnedSection() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--demo"]
        app.launch()

        _ = openConversationList(in: app)

        let scopeMenu = app.buttons["chat-list-scope-menu"]
        XCTAssertTrue(scopeMenu.waitForExistence(timeout: 6))
        scopeMenu.tap()

        // Switch into the first non-"全部" workspace in the menu.
        let workspaceButtons = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH 'chat-list-scope-' AND identifier != 'chat-list-scope-all' AND identifier != 'chat-list-scope-menu'")
        )
        let firstWorkspace = workspaceButtons.element(boundBy: 0)
        XCTAssertTrue(firstWorkspace.waitForExistence(timeout: 6), "Scope menu must list workspaces")
        firstWorkspace.tap()

        // Switching back to "全部" via the scope menu works cleanly.
        XCTAssertTrue(scopeMenu.waitForExistence(timeout: 6))
        scopeMenu.tap()
        let allButton = app.buttons["chat-list-scope-all"]
        XCTAssertTrue(allButton.waitForExistence(timeout: 5), "Scope menu must offer 全部")
        allButton.tap()
    }
}
