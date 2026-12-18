import XCTest
@testable import HappyClawCore

final class ConversationListToolbarLayoutTests: XCTestCase {
    func testWithoutPendingInboxOnlyNewSessionStaysInBar() {
        let layout = HCConversationListToolbarLayout(pendingInboxCount: 0)
        XCTAssertEqual(layout.barActions, [.newSession])
        XCTAssertFalse(layout.showsInboxInBar)
        XCTAssertEqual(layout.overflowActions.first, .inbox, "收件箱没有待处理项时仍能从「⋯」打开")
    }

    func testPendingInboxKeepsBadgeInBarNextToNewSession() {
        let layout = HCConversationListToolbarLayout(pendingInboxCount: 3)
        XCTAssertEqual(layout.barActions, [.inbox, .newSession])
        XCTAssertTrue(layout.showsInboxInBar)
        XCTAssertFalse(layout.overflowActions.contains(.inbox))
    }

    func testBarNeverHoldsMoreThanTwoActionsAndNoActionIsLost() {
        for count in [-1, 0, 1, 99] {
            let layout = HCConversationListToolbarLayout(pendingInboxCount: count)
            XCTAssertLessThanOrEqual(layout.barActions.count, 2)
            XCTAssertEqual(layout.barActions.last, .newSession, "新建对话始终是最显眼的主操作")
            let all = layout.barActions + layout.overflowActions
            XCTAssertEqual(Set(all), Set(HCConversationListToolbarLayout.Action.allCases))
            XCTAssertEqual(all.count, Set(all).count, "同一操作不能同时出现在顶栏和菜单里")
        }
    }

    func testBarContainsOnlyInboxWhenPendingAndNewSession() {
        XCTAssertEqual(
            HCConversationListToolbarLayout(pendingInboxCount: 0).barItems,
            [.action(.newSession)]
        )
        XCTAssertEqual(
            HCConversationListToolbarLayout(pendingInboxCount: 2).barItems,
            [.action(.inbox), .action(.newSession)]
        )
    }

    func testMenuKeepsNewWorkspaceInItsOwnTrailingGroup() {
        for count in [0, 5] {
            let layout = HCConversationListToolbarLayout(pendingInboxCount: count)
            XCTAssertEqual(layout.menuSections.last, [.newWorkspace], "新建工作区单独成组，放在菜单最后")
            XCTAssertFalse(layout.menuSections.contains { $0.isEmpty }, "菜单里不能有空分组")
            XCTAssertEqual(
                Array(layout.overflowActions.drop { $0 == .inbox }.prefix(3)),
                [.commandPalette, .workspaceFiles, .layoutToggle]
            )
        }
    }

    func testScopeTitleLeavesTheNarrowSidebarBar() {
        XCTAssertEqual(HCConversationListToolbarLayout(pendingInboxCount: 0).scopeTitlePlacement, .principal,
                       "iPhone 顶栏横跨全屏，标题仍居中")
        for count in [0, 4] {
            let sidebar = HCConversationListToolbarLayout(pendingInboxCount: count, isSidebarColumn: true)
            XCTAssertEqual(sidebar.scopeTitlePlacement, .sidebarHeader, "iPad 侧栏里标题放到栏下面的整行")
            XCTAssertEqual(sidebar.barActions, [.newSession], "侧栏顶栏只留新建对话，不被挤进系统溢出菜单")
            XCTAssertEqual(sidebar.overflowActions.first, .inbox, "收件箱在「更多」里")
            XCTAssertEqual(sidebar.badgesOverflowButton, count > 0, "有待处理项时「更多」带角标")
            let all = sidebar.barActions + sidebar.overflowActions
            XCTAssertEqual(Set(all), Set(HCConversationListToolbarLayout.Action.allCases))
            XCTAssertEqual(all.count, Set(all).count)
        }
        XCTAssertFalse(HCConversationListToolbarLayout(pendingInboxCount: 3).badgesOverflowButton, "iPhone 收件箱带角标留在顶栏")
    }
}
