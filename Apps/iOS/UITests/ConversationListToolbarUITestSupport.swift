import XCTest

extension XCUIApplication {
    /// 对话列表顶栏：左侧头像，中间标题范围菜单，右侧「更多」（`chat-list-more-menu`）、收件箱（有待处理项时）
    /// 和新建对话；次要操作在「更多」里。返回目标按钮；它不在顶栏时先展开「更多」，并等到菜单项可点。
    @MainActor
    func conversationListAction(_ query: XCUIElement, timeout: TimeInterval = 6) -> XCUIElement {
        if query.waitForExistence(timeout: 1.5), query.isHittable { return query }
        let moreMenu = buttons["chat-list-more-menu"]
        XCTAssertTrue(moreMenu.waitForExistence(timeout: timeout), "对话列表顶栏应有「更多」菜单")
        moreMenu.tap()
        XCTAssertTrue(query.waitForExistence(timeout: timeout), "「更多」菜单里缺少操作：\(query)")
        let hittable = NSPredicate(format: "isHittable == true")
        XCTAssertEqual(
            XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: hittable, object: query)], timeout: timeout),
            .completed,
            "「更多」菜单里的操作应当可点：\(query)"
        )
        return query
    }

    /// 关掉已展开的「⋯」菜单：点菜单外的空白处（菜单下面盖着系统的关闭遮罩，「⋯」本身此时不一定可点），
    /// 再确认 `menuItem` 已消失，后续点击不会被遮罩吞掉。菜单已经自己收起时不点：那一下会落在会话行上把会话打开。
    @MainActor
    func dismissConversationListMenu(showing menuItem: XCUIElement, timeout: TimeInterval = 3) {
        guard menuItem.exists else { return }
        coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.5)).tap()
        XCTAssertTrue(menuItem.waitForNonExistence(timeout: timeout), "「⋯」菜单应已收起")
    }
}
