import XCTest

extension XCUIApplication {
    /// 对话列表顶栏只放标题菜单（`chat-list-scope-menu`）、收件箱（有待处理项时）和新建对话；
    /// 其余操作并入标题菜单。返回目标按钮；它不在顶栏时先展开标题菜单，并等到菜单项可点。
    @MainActor
    func conversationListAction(_ query: XCUIElement, timeout: TimeInterval = 6) -> XCUIElement {
        if query.waitForExistence(timeout: 1.5), query.isHittable { return query }
        let scopeMenu = buttons["chat-list-scope-menu"]
        XCTAssertTrue(scopeMenu.waitForExistence(timeout: timeout), "对话列表顶栏应有标题范围菜单")
        scopeMenu.tap()
        XCTAssertTrue(query.waitForExistence(timeout: timeout), "标题菜单里缺少操作：\(query)")
        let hittable = NSPredicate(format: "isHittable == true")
        XCTAssertEqual(
            XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: hittable, object: query)], timeout: timeout),
            .completed,
            "标题菜单里的操作应当可点：\(query)"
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
