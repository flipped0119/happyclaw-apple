import XCTest
import UIKit

/// 页面跳转回归：
/// - 窄屏对话页 ↔ 收件箱路由栈与「平台」标签页隔离已迁至 `CompactChatInboxNavigationStateTests`。
/// - 宽屏 iPad 收件箱以 sheet 打开并关闭后仍停在对话页。
/// - 会话检查器在长会话里反复打开（耗时由 App 内 `io.happyclaw.interaction` 打点记录）。
final class HappyClawNavigationUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    override func tearDownWithError() throws {
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor
    func testIPadChatInboxSheetDismissesBackToChat() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "宽屏 sheet 用例只在 iPad 上跑")

        // 横屏时双栏布局直接显示侧栏，收件箱按钮在侧栏工具栏上。
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication.happyClaw()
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
        XCTAssertFalse(app.descendants(matching: .any)["appearance-live-preview"].exists, "不能切到「平台」标签页")
    }

    /// 长会话里反复打开检查器。每次打开的点击→首帧耗时写进系统日志（`inspector_open ms=`）。
    @MainActor
    func testSessionInspectorOpensRepeatedlyInLongConversation() throws {
        let app = XCUIApplication.happyClaw()
        // 历史条数可用 TEST_RUNNER_HC_LONG_HISTORY 覆盖，便于对比不同会话长度下的耗时。
        let history = ProcessInfo.processInfo.environment["HC_LONG_HISTORY"] ?? "1500"
        app.launchArguments = ["--demo", "--open-chat", "--demo-long-history=\(history)"]
        app.launch()

        let more = app.buttons["更多会话操作"]
        XCTAssertTrue(more.waitForExistence(timeout: 20))
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        // 入口：button（工具栏/悬浮胶囊一键入口，默认）或 menu（「更多会话操作」菜单）。
        // Folded Duo (vertical system rail) & compact classic chrome intentionally omit the standalone
        // toolbar `ⓘ` button and open Inspector via the `•••` More menu (FLP-553).
        let requestedMenu = ProcessInfo.processInfo.environment["HC_INSPECTOR_ENTRY"] == "menu"
        let direct = app.chatDirectInspectorButton
        let hasCompactFloatingTopCapsule = app.descendants(matching: .any)["compact-floating-top-capsule"].exists
        let expectsDirectButton = !requestedMenu && (isPad || hasCompactFloatingTopCapsule)
        let useMenu = requestedMenu || (!expectsDirectButton && !direct.waitForExistence(timeout: 2))
        if expectsDirectButton {
            XCTAssertTrue(direct.waitForExistence(timeout: 5), "工具栏或悬浮胶囊应有会话详情按钮")
        }
        func openInspector() {
            if useMenu {
                more.tap()
                let item = app.buttons.matching(
                    NSPredicate(format: "label BEGINSWITH '会话详情' AND NOT (identifier IN %@)", ["chat-inspector-button", "compact-floating-context"])
                ).firstMatch
                XCTAssertTrue(item.waitForExistence(timeout: 5))
                item.tap()
            } else {
                XCTAssertTrue(direct.waitForExistence(timeout: 5), "工具栏或悬浮胶囊应有会话详情按钮")
                direct.tap()
            }
        }
        for round in 0..<5 {
            // 端到端耗时：从第一次点击（菜单入口是点开「更多」）到检查器内容出现，含菜单动画和 XCUITest 轮询开销，
            // 只用于对比两种入口；App 内的点击→首帧耗时见系统日志。
            let started = Date()
            openInspector()
            XCTAssertTrue(app.staticTexts["上下文窗口"].waitForExistence(timeout: 10), "第 \(round + 1) 次打开检查器失败")
            print("ui_inspector_open entry=\(useMenu ? "menu" : "button") ms=\(Int(Date().timeIntervalSince(started) * 1000))")
            let inspectorBar = app.navigationBars["会话详情"]
            let inspectorClose = inspectorBar.buttons.element(boundBy: 0)
            if inspectorClose.exists && inspectorClose.isHittable {
                inspectorClose.tap()
            } else if direct.exists && direct.isHittable {
                direct.tap()
            } else {
                XCTAssertTrue(inspectorBar.waitForExistence(timeout: 4))
                inspectorBar.buttons.element(boundBy: 0).tap()
            }
            XCTAssertFalse(app.staticTexts["上下文窗口"].waitForExistence(timeout: 2), "第 \(round + 1) 次关闭检查器失败")
        }
        XCTAssertEqual(app.state, .runningForeground)
    }
}
