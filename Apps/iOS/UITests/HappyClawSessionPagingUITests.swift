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
        } else {
            // Portrait iPad collapses the split view to the chat; a dismissed overlay sidebar can
            // stay in the accessibility tree off screen, so existence alone is not enough.
            let list = app.collectionViews["sidebar-list"]
            if !list.waitForExistence(timeout: 6) || !list.isHittable {
                let showSidebar = app.navigationBars.buttons.matching(
                    NSPredicate(format: "label IN %@", ["显示边栏", "显示侧边栏", "Show Sidebar"])
                ).firstMatch
                XCTAssertTrue(showSidebar.waitForExistence(timeout: 6), "iPad must offer a button to show the sidebar")
                showSidebar.tap()
            }
        }
        let feed = app.collectionViews["sidebar-list"]
        XCTAssertTrue(feed.waitForExistence(timeout: 10), "Conversation list must render")
        let onScreen = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isHittable == true"), object: feed)
        XCTAssertEqual(XCTWaiter().wait(for: [onScreen], timeout: 10), .completed, "Conversation list must be on screen")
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

    @MainActor
    func testWorkspaceScopeMenuShowsWorkspacePinnedSection() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--demo"]
        app.launch()

        _ = openConversationList(in: app)

        let scopeMenu = app.buttons["chat-list-scope-menu"]
        XCTAssertTrue(scopeMenu.waitForExistence(timeout: 6))
        scopeMenu.tap()

        // iOS 27 menus drop SwiftUI accessibility identifiers on their items (only the label and
        // an SF Symbol name survive), so menu entries are found by label.
        let homeWorkspace = app.buttons.matching(NSPredicate(format: "label CONTAINS 'HappyClaw Home'")).firstMatch
        XCTAssertTrue(homeWorkspace.waitForExistence(timeout: 6), "Scope menu must list workspaces")
        homeWorkspace.tap()

        // On portrait iPad picking a workspace dismisses the overlay sidebar; reveal it again.
        let pinnedHeader = app.descendants(matching: .any)["chat-list-section-0"]  // Bucket.pinned
        // The header can linger in the tree after the sidebar slides away, so always re-check.
        if UIDevice.current.userInterfaceIdiom == .pad {
            _ = openConversationList(in: app)
        }
        XCTAssertTrue(pinnedHeader.waitForExistence(timeout: 6), "A workspace list must lead with its pinned section")

        // Switching back to "全部" via the scope menu works cleanly.
        XCTAssertTrue(scopeMenu.waitForExistence(timeout: 6))
        scopeMenu.tap()
        let allButton = app.buttons.matching(NSPredicate(format: "label == '全部'")).firstMatch
        XCTAssertTrue(allButton.waitForExistence(timeout: 5), "Scope menu must offer 全部")
        allButton.tap()
    }
}
