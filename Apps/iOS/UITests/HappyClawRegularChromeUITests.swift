import XCTest
import UIKit

/// #300: one navigation structure per window. Regular width (iPad portrait / landscape, the iPad
/// build on a Mac) shows one split view with a single sidebar toggle, no floating tab bar, and the
/// scope title on its own full-width row; compact width (iPhone) keeps the bottom tab bar and the
/// centred title. Screenshots of every step are attached to the result bundle.
final class HappyClawRegularChromeUITests: XCTestCase {
    private static let sidebarToggleLabels = ["显示边栏", "隐藏边栏", "显示侧边栏", "隐藏侧边栏", "Show Sidebar", "Hide Sidebar"]

    /// Only the before/after screenshot script, on the unchanged base build, sets
    /// `TEST_RUNNER_HC_CHROME_ASSERT=0`; never set it in CI.
    private var asserts: Bool {
        let on = ProcessInfo.processInfo.environment["HC_CHROME_ASSERT"] != "0"
        if !on { print("HappyClawRegularChromeUITests: assertions off (screenshot-only run)") }
        return on
    }

    override func setUpWithError() throws {
        continueAfterFailure = true
    }

    override func tearDownWithError() throws {
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor
    private func snapshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func visibleSidebarToggles(_ app: XCUIApplication) -> [XCUIElement] {
        app.buttons.matching(NSPredicate(format: "label IN %@", Self.sidebarToggleLabels)).allElementsBoundByIndex
            .filter { $0.exists && $0.isHittable }
    }

    @MainActor
    private func launch(_ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.happyClaw()
        app.launchArguments = ["--demo", "--demo-work-items"] + extra
        app.launch()
        return app
    }

    @MainActor
    private func revealSidebar(_ app: XCUIApplication) {
        let list = app.collectionViews["sidebar-list"]
        if list.waitForExistence(timeout: 8), list.isHittable { return }
        let railExpand = app.buttons["collapsed-rail-expand"]
        if railExpand.waitForExistence(timeout: 4), railExpand.isHittable {
            railExpand.tap()
            _ = list.waitForExistence(timeout: 6)
            return
        }
        let show = app.buttons.matching(NSPredicate(format: "label IN %@", ["显示边栏", "显示侧边栏", "Show Sidebar"])).firstMatch
        if show.waitForExistence(timeout: 4) { show.tap() }
        _ = list.waitForExistence(timeout: 6)
    }

    @MainActor
    private func checkRegularChrome(_ app: XCUIApplication, _ step: String) {
        guard asserts else { return }
        XCTAssertLessThanOrEqual(visibleSidebarToggles(app).count, 1, "\(step)：屏幕上只能有一个侧栏开关")
        XCTAssertFalse(app.tabBars.firstMatch.exists && app.tabBars.firstMatch.isHittable, "\(step)：regular 宽度不叠系统标签栏")
    }

    @MainActor
    private func runRegular(orientation: UIDeviceOrientation, tag: String, extra: [String] = []) {
        XCUIDevice.shared.orientation = orientation
        let app = launch(extra)
        revealSidebar(app)
        let scope = app.descendants(matching: .any)["chat-list-scope-menu"]
        let scopeVisible = scope.waitForExistence(timeout: 10) && scope.isHittable
        // Before #300 the narrow bar moved the title into the system overflow (an accent "•••").
        if asserts { XCTAssertTrue(scopeVisible, "\(tag)：范围标题应直接可见，不落进系统溢出菜单") }
        snapshot("\(tag)-1-sidebar")
        checkRegularChrome(app, "\(tag) 侧栏")
        if asserts {
            let newSession = app.buttons["chat-list-new-session"]
            XCTAssertTrue(newSession.waitForExistence(timeout: 4))
            XCTAssertGreaterThan(newSession.frame.minY, scope.frame.minY + 10, "\(tag)：新建胶囊位于底部悬浮玻璃栏，范围切换位于顶部极简单行头")
            let sidebarEdge = app.collectionViews["sidebar-list"].frame.maxX
            let sidebarOverflow = app.buttons.matching(identifier: "TopOverflowBarButtonItem").allElementsBoundByIndex
                .filter { $0.exists && $0.frame.maxX <= sidebarEdge + 1 }
            XCTAssertTrue(sidebarOverflow.isEmpty, "\(tag)：侧栏顶栏没有系统溢出菜单")
            XCTAssertFalse(app.buttons["section-bar-chat"].exists, "\(tag)：统一侧栏顶部不再堆砌 4 大行入口")
            XCTAssertFalse(app.buttons["section-bar-agents"].exists, "\(tag)：智能体已收敛至底部单一原生菜单")
            XCTAssertFalse(app.buttons["section-bar-automations"].exists, "\(tag)：自动化与工作项已收敛至底部单一原生菜单")
            XCTAssertTrue(app.buttons["sidebar-footer-search"].exists, "\(tag)：统一侧栏底部双胶囊包含按需搜索按钮")
            XCTAssertTrue(app.buttons["sidebar-workspace-menu"].exists, "\(tag)：统一侧栏底部双胶囊包含唯一原生菜单按钮")
            XCTAssertFalse(app.otherElements["collapsed-leading-section-rail"].exists, "\(tag)：展开侧栏时互斥隐藏 56pt 折叠图标轨")
        }

        if scopeVisible {
            scope.tap()
            let switcher = app.descendants(matching: .any)["chat-list-scope-switcher"]
            let switcherPushed = switcher.waitForExistence(timeout: 4)
            if asserts {
                XCTAssertTrue(switcherPushed, "\(tag)：点击侧栏顶部工作区标题应在抽屉 NavigationStack 内原地推入工作区页")
            }
            snapshot("\(tag)-2-scope-menu")
            let all = app.buttons.matching(NSPredicate(format: "identifier == 'chat-list-scope-all' OR label == '全部' OR label BEGINSWITH '全部工作区'")).firstMatch
            if all.waitForExistence(timeout: 3) {
                all.tap()
            } else {
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
            }
        }
        if asserts {
            let newSessionAfterPop = app.buttons["chat-list-new-session"]
            XCTAssertTrue(newSessionAfterPop.waitForExistence(timeout: 4) && newSessionAfterPop.isHittable, "\(tag)：从工作区页返回后新建对话位于底部悬浮胶囊，直接可点")
        }

        let sessionButton = app.collectionViews["sidebar-list"]
            .buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'feed-session-'")).firstMatch
        if sessionButton.waitForExistence(timeout: 4) {
            sessionButton.tap()
        } else {
            let fallbackRow = app.collectionViews["sidebar-list"].cells.element(boundBy: 1)
            if fallbackRow.waitForExistence(timeout: 4) { fallbackRow.tap() }
        }
        XCTAssertTrue(app.buttons["chat-files-button"].waitForExistence(timeout: 8), "\(tag)：应打开对话")
        snapshot("\(tag)-3-chat")
        checkRegularChrome(app, "\(tag) 对话")

        if asserts {
            // The conversation list's status filter (inside the compact header filter menu) survives a trip
            // through another section via the single native Menu.
            let filterMenu = app.buttons["sidebar-header-filter-menu"]
            if filterMenu.waitForExistence(timeout: 4), filterMenu.isHittable {
                filterMenu.tap()
                let waiting = app.buttons.matching(NSPredicate(format: "identifier == 'chat-list-filter-waiting' OR label BEGINSWITH '等待'")).firstMatch
                if waiting.waitForExistence(timeout: 3) {
                    waiting.tap()
                    XCTAssertTrue(
                        app.selectUnifiedSidebarMenuItem(identifier: "sidebar-menu-automations", label: "自动化与工作项"),
                        "\(tag)：应能通过单一菜单切到自动化与工作项"
                    )
                    XCTAssertTrue(
                        app.selectUnifiedSidebarMenuItem(identifier: "sidebar-menu-chat", label: "返回对话"),
                        "\(tag)：应能通过单一菜单返回对话"
                    )
                    let activePill = app.buttons["sidebar-active-status-filter-pill"]
                    XCTAssertTrue(activePill.waitForExistence(timeout: 6), "\(tag)：切回对话后状态筛选仍是「等待」")
                    activePill.tap()
                } else {
                    app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
                }
            }
            // Switching to Agents and Automations via the single native Menu keeps the unified sidebar.
            XCTAssertTrue(
                app.selectUnifiedSidebarMenuItem(identifier: "sidebar-menu-agents", label: "智能体"),
                "\(tag)：应能通过单一菜单切到智能体"
            )
            checkRegularChrome(app, "\(tag) 智能体")
            XCTAssertTrue(
                app.selectUnifiedSidebarMenuItem(identifier: "sidebar-menu-automations", label: "自动化与工作项"),
                "\(tag)：应能通过单一菜单切到自动化与工作项"
            )
            checkRegularChrome(app, "\(tag) 自动化")
            XCTAssertTrue(
                app.selectUnifiedSidebarMenuItem(identifier: "sidebar-menu-chat", label: "返回对话"),
                "\(tag)：应能通过单一菜单返回对话"
            )

            // Settings opens as a native large Sheet over the live conversation from the bottom-left glass Menu.
            XCTAssertTrue(
                app.selectUnifiedSidebarMenuItem(identifier: "section-bar-platform", label: "设置与账号"),
                "\(tag)：应能通过底部菜单打开设置与账号"
            )
            let closeSettings = app.buttons["settings-sheet-close"]
            let closeSettingsDetail = app.buttons["settings-sheet-detail-close"]
            let settingsOpened = closeSettings.waitForExistence(timeout: 6) || closeSettingsDetail.waitForExistence(timeout: 2)
            XCTAssertTrue(settingsOpened, "\(tag)：设置应以原生大尺寸 Sheet 呈现")
            snapshot("\(tag)-4-settings")
            if closeSettings.exists && closeSettings.isHittable {
                closeSettings.tap()
            } else if closeSettingsDetail.exists && closeSettingsDetail.isHittable {
                closeSettingsDetail.tap()
            }
        }
        app.terminate()
    }

    @MainActor
    func testRegularWidthChromeHasOneNavigationStructure() throws {
        if UIDevice.current.userInterfaceIdiom != .pad {
            // Compact iPhone: bottom tab bar and centred title stay as they were.
            let app = launch()
            let back = app.waitForChatBackButton(timeout: 10)
            if back.exists, !app.collectionViews["sidebar-list"].exists { back.tap() }
            XCTAssertTrue(app.descendants(matching: .any)["chat-list-scope-menu"].waitForExistence(timeout: 10))
            snapshot("iphone-1-list")
            if asserts {
                XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 4), "iPhone 保留底部标签栏")
                XCTAssertFalse(app.buttons["section-bar-agents"].exists, "iPhone 不显示分区切换条")
            }
            // Pro Max landscape is regular width: still the bottom tab bar, no section bar.
            XCUIDevice.shared.orientation = .landscapeLeft
            snapshot("iphone-2-landscape")
            if asserts {
                XCTAssertFalse(app.buttons["section-bar-agents"].exists, "iPhone 横屏不显示分区切换条")
            }
            return
        }
        runRegular(orientation: .portrait, tag: "portrait")
        runRegular(orientation: .landscapeLeft, tag: "landscape")
        runRegular(orientation: .landscapeLeft, tag: "ipad-on-mac", extra: ["--hc-ipad-on-mac"])
    }
}
