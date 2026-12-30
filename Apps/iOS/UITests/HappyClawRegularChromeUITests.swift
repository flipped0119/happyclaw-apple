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
            // The title has its own row under the bar instead of an ellipsis next to 更多.
            let more = app.buttons["chat-list-more-menu"]
            XCTAssertTrue(more.waitForExistence(timeout: 4))
            XCTAssertGreaterThan(scope.frame.minY, more.frame.minY + 10, "\(tag)：范围标题在顶栏下方单独一行")
            let sidebarEdge = app.collectionViews["sidebar-list"].frame.maxX
            let sidebarOverflow = app.buttons.matching(identifier: "TopOverflowBarButtonItem").allElementsBoundByIndex
                .filter { $0.exists && $0.frame.maxX <= sidebarEdge + 1 }
            XCTAssertTrue(sidebarOverflow.isEmpty, "\(tag)：侧栏顶栏没有系统溢出菜单")
            XCTAssertTrue(app.buttons["section-bar-agents"].exists, "\(tag)：侧栏底部有分区切换")
            // The demo inbox has pending items: it sits in 更多, which carries the count.
            XCTAssertTrue(more.label.contains("待处理"), "\(tag)：「更多」读出收件箱待处理数，当前：\(more.label)")
        }

        if scopeVisible {
            scope.tap()
            snapshot("\(tag)-2-scope-menu")
            // Menu items keep their label but not always their identifier ("全部、13" is the filter chip).
            let all = app.buttons.matching(NSPredicate(format: "identifier == 'chat-list-scope-all' OR label == '全部'")).firstMatch
            if all.waitForExistence(timeout: 3) {
                all.tap()
            } else {
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
            }
        }
        if asserts {
            XCTAssertTrue(app.buttons["chat-list-new-session"].isHittable, "\(tag)：新建对话直接在侧栏顶栏，不在溢出菜单里")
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
            // The conversation list's filter survives a trip through another section.
            let waiting = app.buttons["chat-list-filter-waiting"]
            if waiting.waitForExistence(timeout: 4), waiting.isHittable {
                waiting.tap()
                app.buttons["section-bar-automations"].tap()
                app.buttons["section-bar-chat"].tap()
                // The sidebar comes back as it was left (open), with the filter still applied.
                let back = app.buttons["chat-list-filter-waiting"]
                XCTAssertTrue(back.waitForExistence(timeout: 6))
                XCTAssertTrue(back.isSelected, "\(tag)：切回对话后状态筛选仍是「等待」")
                back.tap() // back to 全部 for the rest of the run
                app.buttons["chat-list-filter-all"].firstMatch.tap()
            }
            // The 智能体 selection survives a trip through another section (only one is mounted).
            app.buttons["section-bar-agents"].tap()
            let firstProfile = app.collectionViews.cells.element(boundBy: 1)
            if firstProfile.waitForExistence(timeout: 6) {
                firstProfile.tap()
                let selected = app.collectionViews.cells.matching(NSPredicate(format: "isSelected == true")).firstMatch.label
                app.buttons["section-bar-automations"].tap()
                app.buttons["section-bar-agents"].tap()
                let again = app.collectionViews.cells.matching(NSPredicate(format: "isSelected == true")).firstMatch
                XCTAssertTrue(again.waitForExistence(timeout: 6), "\(tag)：切回智能体仍有选中项")
                XCTAssertEqual(again.label, selected, "\(tag)：切回智能体保留原来的选中项")
            }
            app.buttons["section-bar-platform"].tap()
            XCTAssertTrue(app.buttons["section-bar-chat"].waitForExistence(timeout: 6), "\(tag)：设置分区底部能切回对话")
            snapshot("\(tag)-4-settings")
            app.buttons["section-bar-chat"].tap()
        }
        app.terminate()
    }

    @MainActor
    func testRegularWidthChromeHasOneNavigationStructure() throws {
        if UIDevice.current.userInterfaceIdiom != .pad {
            // Compact iPhone: bottom tab bar and centred title stay as they were.
            let app = launch()
            let back = app.navigationBars.buttons.element(boundBy: 0)
            if back.waitForExistence(timeout: 10), !app.collectionViews["sidebar-list"].exists { back.tap() }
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
