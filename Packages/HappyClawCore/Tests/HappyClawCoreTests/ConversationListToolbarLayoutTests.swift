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

    func testMoreMenuSitsRightBeforeNewSession() {
        XCTAssertEqual(
            HCConversationListToolbarLayout(pendingInboxCount: 0).barItems,
            [.moreMenu, .action(.newSession)]
        )
        XCTAssertEqual(
            HCConversationListToolbarLayout(pendingInboxCount: 2).barItems,
            [.action(.inbox), .moreMenu, .action(.newSession)]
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
}
