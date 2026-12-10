import XCTest
import UIKit

/// 页面跳转回归：
/// - 对话页 → 收件箱 → 返回，必须回到对话页，不切到「平台」，返回目标不能是「账号与服务器设置」。
/// - 会话检查器在长会话里反复打开（耗时由 App 内 `io.happyclaw.interaction` 打点记录）。
final class HappyClawNavigationUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    override func tearDownWithError() throws {
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor
    func testChatInboxBackReturnsToConversationList() throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .pad, "窄屏导航栈用例只在 iPhone 上跑")

        let app = XCUIApplication()
        app.launchArguments = ["--demo"]
        app.launch()

        // 先在平台标签页里停在「账号与服务器设置」，复现旧问题的前置条件。
        let back = app.navigationBars.buttons.element(boundBy: 0)
        XCTAssertTrue(back.waitForExistence(timeout: 12), "演示模式启动后应在对话详情页")
        back.tap()
        let tabBar = app.tabBars.firstMatch
        XCTAssertTrue(tabBar.waitForExistence(timeout: 6))
        tabBar.buttons["我的"].tap()
        let settingsRow = app.staticTexts["账号与服务器设置"]
        for _ in 0..<4 where !settingsRow.isHittable { app.swipeUp() }
        XCTAssertTrue(settingsRow.waitForExistence(timeout: 6), "「我的」应有「账号与服务器设置」")
        settingsRow.tap()
        XCTAssertTrue(app.navigationBars["账号与服务器设置"].waitForExistence(timeout: 6))
        tabBar.buttons["对话"].tap()

        // 从对话页打开收件箱。
        // 收件箱有待处理项时在顶栏，否则在「⋯」菜单里。
        app.conversationListAction(app.buttons["chat-inbox-button"]).tap()
        let inboxBar = app.navigationBars.matching(NSPredicate(format: "identifier BEGINSWITH '待处理收件箱'")).firstMatch
        XCTAssertTrue(inboxBar.waitForExistence(timeout: 6), "收件箱应在对话导航栈内打开")
        XCTAssertFalse(app.navigationBars["账号与服务器设置"].exists, "打开收件箱不能切到「平台」标签页")

        let inboxBack = inboxBar.buttons.element(boundBy: 0)
        XCTAssertTrue(inboxBack.waitForExistence(timeout: 4))
        XCTAssertNotEqual(inboxBack.label, "账号与服务器设置", "收件箱的返回目标不能是「账号与服务器设置」")
        inboxBack.tap()

        XCTAssertTrue(app.navigationBars["对话"].waitForExistence(timeout: 6), "返回后应回到对话页")
        XCTAssertTrue(app.buttons["chat-list-new-session"].waitForExistence(timeout: 4), "返回后对话列表顶栏仍在")
        XCTAssertTrue(tabBar.buttons["对话"].isSelected, "返回后仍停在「对话」标签页")
        XCTAssertFalse(app.navigationBars["账号与服务器设置"].exists)
    }

    @MainActor
    func testIPadChatInboxSheetDismissesBackToChat() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "宽屏 sheet 用例只在 iPad 上跑")

        // 横屏时双栏布局直接显示侧栏，收件箱按钮在侧栏工具栏上。
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchArguments = ["--demo"]
        app.launch()

        let newSession = app.buttons["chat-list-new-session"]
        if !newSession.waitForExistence(timeout: 12) {
            let showSidebar = app.buttons.matching(NSPredicate(format: "label IN %@", ["Show Sidebar", "显示边栏", "显示侧边栏"])).firstMatch
            if showSidebar.exists { showSidebar.tap() }
        }
        XCTAssertTrue(newSession.waitForExistence(timeout: 6), "侧栏工具栏应有新建对话按钮")
        app.conversationListAction(app.buttons["chat-inbox-button"]).tap()
        let close = app.buttons["chat-inbox-close"]
        XCTAssertTrue(close.waitForExistence(timeout: 6), "宽屏收件箱应以 sheet 打开")
        XCTAssertTrue(app.navigationBars.matching(NSPredicate(format: "identifier BEGINSWITH '待处理收件箱'")).firstMatch.exists)
        close.tap()
        XCTAssertFalse(close.waitForExistence(timeout: 2), "关闭后 sheet 应收起")
        XCTAssertTrue(app.buttons["工作区文件与 Git 变更"].waitForExistence(timeout: 6), "关闭后仍在对话页")
        XCTAssertFalse(app.staticTexts["实时主题画廊"].exists, "不能切到「平台」标签页")
    }

    /// 长会话里反复打开检查器。每次打开的点击→首帧耗时写进系统日志（`inspector_open ms=`）。
    @MainActor
    func testSessionInspectorOpensRepeatedlyInLongConversation() throws {
        let app = XCUIApplication()
        // 历史条数可用 TEST_RUNNER_HC_LONG_HISTORY 覆盖，便于对比不同会话长度下的耗时。
        let history = ProcessInfo.processInfo.environment["HC_LONG_HISTORY"] ?? "1500"
        app.launchArguments = ["--demo", "--demo-long-history=\(history)"]
        app.launch()

        let more = app.buttons["更多会话操作"]
        XCTAssertTrue(more.waitForExistence(timeout: 20))
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        // 入口：button（工具栏一键入口，默认）或 menu（「更多会话操作」菜单，修复前唯一的入口）。
        let viaMenu = ProcessInfo.processInfo.environment["HC_INSPECTOR_ENTRY"] == "menu"
        let direct = app.buttons["chat-inspector-button"]
        func toggleInspector() {
            if viaMenu {
                more.tap()
                let item = app.buttons.matching(NSPredicate(format: "label BEGINSWITH '会话详情' AND NOT (identifier == 'chat-inspector-button')")).firstMatch
                XCTAssertTrue(item.waitForExistence(timeout: 5))
                item.tap()
            } else {
                XCTAssertTrue(direct.waitForExistence(timeout: 5), "工具栏应有会话详情按钮")
                direct.tap()
            }
        }
        for round in 0..<5 {
            // 端到端耗时：从第一次点击（菜单入口是点开「更多」）到检查器内容出现，含菜单动画和 XCUITest 轮询开销，
            // 只用于对比两种入口；App 内的点击→首帧耗时见系统日志。
            let started = Date()
            toggleInspector()
            XCTAssertTrue(app.staticTexts["上下文窗口"].waitForExistence(timeout: 10), "第 \(round + 1) 次打开检查器失败")
            print("ui_inspector_open entry=\(viaMenu ? "menu" : "button") ms=\(Int(Date().timeIntervalSince(started) * 1000))")
            if isPad {
                toggleInspector()
            } else {
                let inspectorBar = app.navigationBars["会话检查器"]
                XCTAssertTrue(inspectorBar.waitForExistence(timeout: 4))
                inspectorBar.buttons.element(boundBy: 0).tap()
            }
            XCTAssertFalse(app.staticTexts["上下文窗口"].waitForExistence(timeout: 2), "第 \(round + 1) 次关闭检查器失败")
        }
        XCTAssertEqual(app.state, .runningForeground)
    }
}
