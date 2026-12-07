import XCTest

extension XCUIApplication {
    /// 对话列表顶栏只放收件箱（有待处理项时）和新建对话，其余操作在「⋯」（`chat-list-more-menu`）里。
    /// 返回目标按钮；它不在顶栏时先展开「⋯」菜单。
    @MainActor
    func conversationListAction(_ query: XCUIElement, timeout: TimeInterval = 6) -> XCUIElement {
        if query.waitForExistence(timeout: 1.5), query.isHittable { return query }
        let more = buttons["chat-list-more-menu"]
        XCTAssertTrue(more.waitForExistence(timeout: timeout), "对话列表顶栏应有「⋯」更多操作菜单")
        more.tap()
        XCTAssertTrue(query.waitForExistence(timeout: timeout), "「⋯」菜单里缺少操作：\(query)")
        return query
    }
}
