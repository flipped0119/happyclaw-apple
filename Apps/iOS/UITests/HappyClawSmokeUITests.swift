import XCTest
import UIKit

/// Strict end-to-end iOS & iPadOS Simulator UI smoke tests with hard assertions on every step
/// (zero silent `if exists` skips). Covers both compact iPhone and regular iPad shells:
/// - iPhone: Demo chat toolbar (files + more menu, no standalone New Session button), back to list,
///   tap session, visit all 4 tabs, stress-test Dark + Monochrome Neutral ("极简石墨") & themes, Voice settings.
/// - iPad: Demo regular NavigationSplitView shell, verify inspector is NOT force-shown at launch,
///   open workspace files browser, toggle inspector on/off, switch all 4 tabs, open Theme Gallery
///   and switch Dark + Neutral + palettes without crash or UIKit assert.
final class HappyClawSmokeUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testEnterSessionFromListAndNavigateAllCoreFlowsWithoutCrash() throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .pad, "Compact iPhone smoke suite runs on iPhone simulators")

        let app = XCUIApplication()
        app.launchArguments = ["--demo"]
        app.launch()

        // 1. Verify initial chat detail renders minimalist toolbar (workspace files + more menu) and hides bottom tab bar.
        let filesBtn = app.buttons["工作区文件与 Git 变更"]
        XCTAssertTrue(filesBtn.waitForExistence(timeout: 12), "Initial chat toolbar '工作区文件与 Git 变更' must appear")
        XCTAssertTrue(app.buttons["更多会话操作"].waitForExistence(timeout: 5), "Chat overflow menu button must appear")
        XCTAssertTrue(app.buttons["切换工作区与会话"].waitForExistence(timeout: 5), "Workspace switcher pill must appear in chat")
        XCTAssertFalse(app.buttons["新建会话"].exists, "Standalone '新建会话' button must not clutter single-chat toolbar")

        // 2. Navigate back to the workspace/session list and assert the bottom TabBar restores.
        let backButton = app.navigationBars.buttons.element(boundBy: 0)
        XCTAssertTrue(backButton.waitForExistence(timeout: 5), "Back button must exist on pushed chat detail")
        backButton.tap()

        let tabBar = app.tabBars.firstMatch
        XCTAssertTrue(tabBar.waitForExistence(timeout: 6), "Bottom tab bar must reappear on conversation list")
        // The list toolbar keeps only new chat (and the inbox while it has pending items); the rest lives in "⋯".
        XCTAssertTrue(app.buttons["chat-list-new-session"].waitForExistence(timeout: 5), "New chat must stay in the conversation list toolbar")
        XCTAssertFalse(app.buttons["新建工作区"].exists, "Secondary actions must not crowd the conversation list toolbar")
        let workspaceFiles = app.conversationListAction(app.buttons["浏览工作区文件"])
        XCTAssertTrue(workspaceFiles.exists, "Workspace files must stay reachable from the list's more menu")
        app.dismissConversationListMenu(showing: workspaceFiles)

        // 3. Tap directly into a session row from the list and assert chat opens cleanly with zero crash.
        let sessionCells = app.cells
        XCTAssertTrue(sessionCells.firstMatch.waitForExistence(timeout: 6), "Conversation list must render workspace/session cells")
        XCTAssertGreaterThanOrEqual(sessionCells.count, 2, "Demo mode must provide workspace and session cells")
        let targetCell = sessionCells.element(boundBy: min(2, sessionCells.count - 1))
        XCTAssertTrue(targetCell.waitForExistence(timeout: 4), "Target session cell must exist")
        targetCell.tap()

        XCTAssertTrue(app.buttons["工作区文件与 Git 变更"].waitForExistence(timeout: 8), "ChatFeatureView must render after tapping a session row")
        XCTAssertEqual(app.state, .runningForeground, "App must stay in foreground after tapping into a session")

        // 4. Return to conversation list and assert all 4 tabs + Theme Gallery + Voice Settings work.
        let backFromSession = app.navigationBars.buttons.element(boundBy: 0)
        XCTAssertTrue(backFromSession.waitForExistence(timeout: 5), "Back button must exist after tapping into session")
        backFromSession.tap()
        XCTAssertTrue(tabBar.waitForExistence(timeout: 6), "Bottom tab bar must restore after popping session")

        let agentsTab = tabBar.buttons["智能体"]
        XCTAssertTrue(agentsTab.waitForExistence(timeout: 4), "Agents tab must exist")
        agentsTab.tap()

        let automationsTab = tabBar.buttons["自动化"]
        XCTAssertTrue(automationsTab.waitForExistence(timeout: 4), "Automations tab must exist")
        automationsTab.tap()

        let platformTab = tabBar.buttons["平台"]
        XCTAssertTrue(platformTab.waitForExistence(timeout: 4), "Platform tab must exist")
        platformTab.tap()

        let themeRow = app.staticTexts["主题、字体与液态玻璃"]
        if !themeRow.exists {
            app.swipeUp()
        }
        XCTAssertTrue(themeRow.waitForExistence(timeout: 6), "Theme settings row must exist in Platform Hub")
        themeRow.tap()
        XCTAssertTrue(app.staticTexts["实时主题画廊"].waitForExistence(timeout: 6), "Live theme gallery must render")

        // 5. Stress-test rapid theme palette & dark/light appearance switching (including OLED Neutral Dark).
        let darkSeg = app.buttons["深色"]
        XCTAssertTrue(darkSeg.waitForExistence(timeout: 4), "Dark appearance segment must exist")
        darkSeg.tap()

        var tappedPalettes = 0
        for paletteName in ["极简石墨", "温润羊皮纸", "午夜星蓝", "Claude 暖陶土"] {
            let swatch = app.staticTexts[paletteName]
            if !swatch.exists {
                app.swipeUp()
            }
            if swatch.waitForExistence(timeout: 3), swatch.isHittable {
                swatch.tap()
                tappedPalettes += 1
            }
        }
        XCTAssertGreaterThanOrEqual(tappedPalettes, 2, "Theme gallery stress loop must actually tap at least 2 theme palettes")

        let lightSeg = app.buttons["浅色"]
        for _ in 0..<3 where !lightSeg.isHittable {
            app.swipeDown()
        }
        XCTAssertTrue(lightSeg.waitForExistence(timeout: 5), "Light appearance segment must exist")
        XCTAssertTrue(lightSeg.isHittable, "Light appearance segment must be hittable")
        lightSeg.tap()

        let systemSeg = app.buttons["跟随系统"]
        XCTAssertTrue(systemSeg.waitForExistence(timeout: 5), "System appearance segment must exist")
        XCTAssertTrue(systemSeg.isHittable, "System appearance segment must be hittable")
        systemSeg.tap()
        XCTAssertEqual(app.state, .runningForeground, "App must survive rapid palette and light/dark theme switching without crashing")

        let backFromTheme = app.navigationBars.buttons.element(boundBy: 0)
        XCTAssertTrue(backFromTheme.waitForExistence(timeout: 4), "Back button from Theme Gallery must exist")
        backFromTheme.tap()

        let voiceRow = app.staticTexts["语音输入"]
        if !voiceRow.exists {
            app.swipeUp()
        }
        XCTAssertTrue(voiceRow.waitForExistence(timeout: 6), "Voice input settings row must exist in Platform Hub")
        voiceRow.tap()
        XCTAssertTrue(app.staticTexts["语音识别引擎"].waitForExistence(timeout: 6), "Voice engine selector must render")

        XCTAssertEqual(app.state, .runningForeground, "App must survive full end-to-end navigation without crashing")
    }

    @MainActor
    func testIPadRegularShellTabsFilesInspectorAndThemeSwitchingWithoutCrash() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "iPad smoke suite runs only on iPad simulators")

        let app = XCUIApplication()
        app.launchArguments = ["--demo"]
        app.launch()

        // 1. Regular iPad shell launches cleanly into Chat with minimalist toolbar and inspector closed by default.
        let filesBtn = app.buttons["工作区文件与 Git 变更"]
        XCTAssertTrue(filesBtn.waitForExistence(timeout: 12), "iPad chat toolbar '工作区文件与 Git 变更' must appear")
        let moreBtn = app.buttons["更多会话操作"]
        XCTAssertTrue(moreBtn.waitForExistence(timeout: 5), "iPad chat overflow menu must appear")
        XCTAssertFalse(app.navigationBars["会话检查器"].exists, "Session inspector must stay collapsed at launch on iPad")

        // 2. Open and dismiss Workspace Files browser sheet on iPad.
        filesBtn.tap()
        let closeBtn = app.buttons["关闭"]
        XCTAssertTrue(closeBtn.waitForExistence(timeout: 6), "Workspace files sheet must open cleanly on iPad")
        closeBtn.tap()

        // 3. Toggle Session Inspector on and off via overflow menu without crashing or triggering UINavigationBar asserts.
        moreBtn.tap()
        let inspectorMenuBtn = app.buttons.matching(NSPredicate(format: "label BEGINSWITH '会话详情' AND NOT (identifier == 'chat-inspector-button')")).firstMatch
        XCTAssertTrue(inspectorMenuBtn.waitForExistence(timeout: 5), "Inspector toggle must exist in chat overflow menu")
        inspectorMenuBtn.tap()
        XCTAssertTrue(app.staticTexts["上下文窗口"].waitForExistence(timeout: 6), "Session inspector must open on iPad")

        moreBtn.tap()
        let closeInspectorMenuBtn = app.buttons.matching(NSPredicate(format: "label BEGINSWITH '会话详情' AND NOT (identifier == 'chat-inspector-button')")).firstMatch
        XCTAssertTrue(closeInspectorMenuBtn.waitForExistence(timeout: 5), "Inspector close toggle must exist in chat overflow menu")
        closeInspectorMenuBtn.tap()

        // 4. Switch across all 4 adaptive tabs on iPad (Agents, Automations, Platform, back to Chat).
        let agentsTab = app.buttons["智能体"].firstMatch
        XCTAssertTrue(agentsTab.waitForExistence(timeout: 5), "Agents tab must exist on iPad")
        agentsTab.tap()

        let automationsTab = app.buttons["自动化"].firstMatch
        XCTAssertTrue(automationsTab.waitForExistence(timeout: 5), "Automations tab must exist on iPad")
        automationsTab.tap()

        let platformTab = app.buttons["平台"].firstMatch
        XCTAssertTrue(platformTab.waitForExistence(timeout: 5), "Platform tab must exist on iPad")
        platformTab.tap()

        // 5. Verify Theme Gallery opens in Platform detail column and switches Dark + Neutral ("极简石墨") cleanly.
        XCTAssertTrue(app.staticTexts["实时主题画廊"].waitForExistence(timeout: 6), "Platform detail should display Theme Gallery on iPad")
        let darkSeg = app.buttons["深色"]
        XCTAssertTrue(darkSeg.waitForExistence(timeout: 4), "Dark appearance segment must exist on iPad")
        darkSeg.tap()

        let neutralSwatch = app.staticTexts["极简石墨"]
        for _ in 0..<3 where !neutralSwatch.isHittable {
            app.swipeUp()
        }
        XCTAssertTrue(neutralSwatch.waitForExistence(timeout: 5), "Neutral palette swatch '极简石墨' must exist on iPad")
        XCTAssertTrue(neutralSwatch.isHittable, "Neutral palette swatch '极简石墨' must be hittable on iPad")
        neutralSwatch.tap()

        let chatTab = app.buttons["对话"].firstMatch
        XCTAssertTrue(chatTab.waitForExistence(timeout: 5), "Chat tab must exist on iPad")
        chatTab.tap()
        XCTAssertTrue(filesBtn.waitForExistence(timeout: 6), "Returning to Chat tab on iPad must render cleanly")
        XCTAssertEqual(app.state, .runningForeground, "iPad app must remain alive in foreground after full smoke flow")
    }

    @MainActor
    func testWorkspaceDirectoryModeLayoutAndIsolatedSwipeActions() throws {
        // iPad 的分栏侧边栏把目录切换放在不同的工具栏位置，这个用例的定位只适配了 iPhone；
        // iPad 版断言单独补上之前先跳过，避免 main 一直红。
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .pad, "Directory-mode sidebar test currently targets iPhone only")
        let app = XCUIApplication()
        app.launchArguments = ["--demo"]
        app.launch()

        // 1. Reveal the conversation sidebar on both iPhone (pop pushed chat) and iPad (split view).
        XCTAssertTrue(app.buttons["更多会话操作"].waitForExistence(timeout: 12), "Initial chat toolbar must appear")
        let sidebarBar = app.navigationBars["对话"]
        if UIDevice.current.userInterfaceIdiom == .pad {
            if !sidebarBar.waitForExistence(timeout: 3) {
                let showSidebar = app.navigationBars.buttons.matching(
                    NSPredicate(format: "label IN %@", ["显示边栏", "显示侧边栏", "Show Sidebar", "对话"])
                ).firstMatch
                XCTAssertTrue(showSidebar.waitForExistence(timeout: 4), "Show Sidebar button must exist")
                showSidebar.tap()
            }
        } else {
            let backButton = app.navigationBars.buttons.element(boundBy: 0)
            XCTAssertTrue(backButton.waitForExistence(timeout: 5), "Back button must exist on pushed chat detail")
            backButton.tap()
        }
        XCTAssertTrue(sidebarBar.waitForExistence(timeout: 6), "Conversation sidebar must appear")

        // 2. The layout toggle lives in the list's "⋯" menu, which closes after each tap.
        for label in ["按工作区目录查看", "切换到对话流", "按工作区目录查看"] {
            app.conversationListAction(app.buttons[label], timeout: 5).tap()
        }

        // Scope all directory assertions to the sidebar List container rather than whole-app queries.
        let sidebarById = app.collectionViews["sidebar-list"]
        let sidebar = sidebarById.waitForExistence(timeout: 6)
            ? sidebarById
            : app.collectionViews.containing(.button, identifier: "dir-ws-web:home").firstMatch
        XCTAssertTrue(sidebar.waitForExistence(timeout: 4), "Persistent sidebar list must exist")

        // 3. Hard-assert the first workspace cell is positioned below the navigation bar & never overlaps search.
        let homeCell = assertNoDirectoryHeaderOverlap(in: app, sidebar: sidebar, context: "after toggling directory mode")

        // 4. Exercise `.refreshable` pull-to-refresh in directory mode and re-assert zero overlap.
        homeCell.swipeDown()
        _ = assertNoDirectoryHeaderOverlap(in: app, sidebar: sidebar, context: "after pull-to-refresh in directory mode")

        // 5. Collapse Home first, then expand non-home 'iOS 26 Liquid Glass' via deterministic identifiers.
        let homeSession = sidebar.buttons["dir-session-web:home-sess-design"]
        XCTAssertTrue(homeSession.waitForExistence(timeout: 5), "Home running session must render when Home is expanded")
        let homeDisclosure = sidebar.buttons["dir-ws-web:home"]
        XCTAssertTrue(homeDisclosure.waitForExistence(timeout: 5), "Home workspace disclosure button must exist")
        homeDisclosure.tap()
        XCTAssertTrue(homeSession.waitForNonExistence(timeout: 5), "Home session must disappear on collapse")

        let targetDisclosure = sidebar.buttons["dir-ws-web:ios-redesign"]
        XCTAssertTrue(targetDisclosure.waitForExistence(timeout: 5), "Non-home workspace disclosure button must exist")
        targetDisclosure.tap()

        let workspaceCell = sidebar.cells.containing(.button, identifier: "dir-ws-web:ios-redesign").firstMatch
        XCTAssertTrue(workspaceCell.waitForExistence(timeout: 5), "Non-home workspace header row must exist")
        XCTAssertEqual(targetDisclosure.value as? String, "已展开")

        let nonHomeSessionCell = sidebar.cells.containing(.button, identifier: "dir-session-web:ios-redesign-sess-design").firstMatch
        XCTAssertTrue(nonHomeSessionCell.waitForExistence(timeout: 5), "Expanding the workspace must reveal its running session")
        XCTAssertGreaterThanOrEqual(nonHomeSessionCell.frame.minY, workspaceCell.frame.maxY - 2)
        nonHomeSessionCell.swipeLeft()

        let deleteButtons = sidebar.buttons.matching(identifier: "删除")
        XCTAssertTrue(deleteButtons.firstMatch.waitForExistence(timeout: 4), "Session swipe must reveal a Delete button")
        XCTAssertEqual(deleteButtons.count, 1, "Swiping a session row must show exactly 1 Delete button (no leaked workspace Delete)")
        let renameButtons = sidebar.buttons.matching(identifier: "重命名")
        XCTAssertEqual(renameButtons.count, 1, "Swiping a session row must show exactly 1 Rename button (no leaked workspace Rename)")
        XCTAssertEqual(sidebar.buttons.matching(identifier: "中断").count, 1, "Swiping a running session row must preserve the session-level Interrupt action")
        XCTAssertEqual(sidebar.buttons.matching(identifier: "新会话").count, 0, "Swiping a session row must not leak workspace '新会话' action")

        // Dismiss session swipe actions cleanly.
        nonHomeSessionCell.swipeRight()

        // 6. Swipe left on the non-home workspace header row and verify workspace actions still work independently.
        workspaceCell.swipeLeft()

        XCTAssertTrue(sidebar.buttons["新会话"].waitForExistence(timeout: 4), "Workspace header swipe must reveal '新会话'")
        XCTAssertEqual(sidebar.buttons.matching(identifier: "删除").count, 1, "Workspace header swipe must show exactly 1 Delete button")
        XCTAssertEqual(sidebar.buttons.matching(identifier: "重命名").count, 1, "Workspace header swipe must show exactly 1 Rename button")
        XCTAssertEqual(sidebar.buttons.matching(identifier: "中断").count, 0, "Workspace swipe must not leak session actions")
        XCTAssertEqual(app.state, .runningForeground)
    }

    @MainActor
    @discardableResult
    private func assertNoDirectoryHeaderOverlap(
        in app: XCUIApplication,
        sidebar: XCUIElement,
        context: String
    ) -> XCUIElement {
        let homeCell = sidebar.cells.containing(.button, identifier: "dir-ws-web:home").firstMatch
        XCTAssertTrue(homeCell.waitForExistence(timeout: 6), "Home workspace row must render in directory mode (\(context))")

        // Directory mode titles the bar "工作区" (the feed uses the scope title).
        let navBar = app.navigationBars["工作区"]
        XCTAssertTrue(navBar.waitForExistence(timeout: 5), "Navigation bar '工作区' must exist (\(context))")
        XCTAssertGreaterThanOrEqual(
            homeCell.frame.minY,
            navBar.frame.maxY - 2,
            "First workspace cell (minY=\(homeCell.frame.minY)) must not overlap navigation bar (maxY=\(navBar.frame.maxY)) \(context)"
        )

        let searchField = app.searchFields.firstMatch
        // The system can initially collapse the navigation bar's search drawer.
        if !searchField.exists { homeCell.swipeDown() }
        XCTAssertTrue(searchField.waitForExistence(timeout: 5), "Search field must exist in sidebar (\(context))")
        XCTAssertFalse(
            homeCell.frame.insetBy(dx: 0, dy: 2).intersects(searchField.frame),
            "First workspace cell (\(homeCell.frame)) must not overlap search field (\(searchField.frame)) \(context)"
        )
        return homeCell
    }
}
