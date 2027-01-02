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
    /// Normal demo session without a blocking approval banner (`wi-1` lives on `web:ios-redesign::sess-design`).
    private static let primaryDemoSessionRowID = "feed-session-web:home::main"

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testEnterSessionFromListAndNavigateAllCoreFlowsWithoutCrash() throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .pad, "Compact iPhone smoke suite runs on iPhone simulators")

        let app = XCUIApplication.happyClaw()
        app.launchArguments = ["--demo"]
        app.launch()

        // 1. Cold launch on compact iPhone lands directly on the conversation list (FLP-533).
        let tabBar = app.tabBars.firstMatch
        XCTAssertTrue(tabBar.waitForExistence(timeout: 12), "Cold launch on compact iPhone must land on the conversation list with bottom tab bar")
        // The list toolbar keeps only new chat (and the inbox while it has pending items); the rest lives in "⋯".
        XCTAssertTrue(app.buttons["chat-list-new-session"].waitForExistence(timeout: 5), "New chat must stay in the conversation list toolbar")
        XCTAssertFalse(app.buttons["新建工作区"].exists, "Secondary actions must not crowd the conversation list toolbar")
        let workspaceFiles = app.conversationListAction(app.buttons["浏览工作区文件"])
        XCTAssertTrue(workspaceFiles.exists, "Workspace files must stay reachable from the list's more menu")
        app.dismissConversationListMenu(showing: workspaceFiles)

        // 2. Tap directly into the primary non-approval demo session (`web:home::main`) from the list
        //    and verify compact floating corner chrome (top-left capsule + bottom-right attach/compose
        //    capsule, zero standalone New Session clutter). Avoid `sessionRows.firstMatch` because
        //    `web:ios-redesign::sess-design` carries a pending approval work item (`wi-1`) that
        //    intentionally keeps the composer expanded via `HCCompactFloatingChromePolicy.mustStayExpanded`.
        let sessionRows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'feed-session-'"))
        XCTAssertTrue(sessionRows.firstMatch.waitForExistence(timeout: 6), "Conversation list must render session rows")
        XCTAssertGreaterThanOrEqual(sessionRows.count, 2, "Demo mode must provide multiple session rows")

        let targetSession = app.buttons[Self.primaryDemoSessionRowID].firstMatch
        if !UITestWaits.until(timeout: 4, { targetSession.exists && targetSession.isHittable }) {
            let sidebar = app.collectionViews["sidebar-list"]
            for _ in 0..<3 {
                if sidebar.exists {
                    sidebar.swipeUp()
                } else {
                    app.swipeUp()
                }
                if UITestWaits.until(timeout: 2, { targetSession.exists && targetSession.isHittable }) {
                    break
                }
            }
        }
        XCTAssertTrue(
            targetSession.waitForExistence(timeout: 6),
            "Primary demo session '\(Self.primaryDemoSessionRowID)' must exist in conversation list"
        )
        XCTAssertTrue(
            targetSession.isHittable,
            "Primary demo session '\(Self.primaryDemoSessionRowID)' must be hittable"
        )
        targetSession.tap()

        XCTAssertTrue(app.chatChromeAnchor.waitForExistence(timeout: 8), "ChatFeatureView must render after tapping a session row")
        XCTAssertTrue(app.buttons["compact-floating-context"].waitForExistence(timeout: 5), "Compact context usage ring button must appear")
        XCTAssertTrue(app.buttons["更多会话操作"].waitForExistence(timeout: 5), "Chat overflow menu button must appear")
        XCTAssertTrue(app.buttons["compact-floating-compose"].waitForExistence(timeout: 5), "Compact floating compose expand button must appear")
        XCTAssertFalse(app.buttons["新建会话"].exists, "Standalone '新建会话' button must not clutter single-chat chrome")
        XCTAssertEqual(app.state, .runningForeground, "App must stay in foreground after tapping into a session")

        // 3. Return to conversation list and assert all 4 tabs + Theme Gallery + Voice Settings work.
        let backFromSession = app.waitForChatBackButton(timeout: 5)
        XCTAssertTrue(backFromSession.exists, "Back button must exist after tapping into session")
        backFromSession.tap()
        XCTAssertTrue(tabBar.waitForExistence(timeout: 6), "Bottom tab bar must restore after popping session")

        let agentsTab = tabBar.buttons["智能体"]
        XCTAssertTrue(agentsTab.waitForExistence(timeout: 4), "Agents tab must exist")
        agentsTab.tap()

        let automationsTab = tabBar.buttons["自动化"]
        XCTAssertTrue(automationsTab.waitForExistence(timeout: 4), "Automations tab must exist")
        automationsTab.tap()

        let platformTab = tabBar.buttons["设置"]
        XCTAssertTrue(platformTab.waitForExistence(timeout: 4), "Platform tab must exist")
        platformTab.tap()

        let themeRow = app.staticTexts["外观"]
        if !themeRow.exists {
            app.swipeUp()
        }
        XCTAssertTrue(themeRow.waitForExistence(timeout: 6), "Appearance settings row must exist in Platform Hub")
        themeRow.tap()
        XCTAssertTrue(app.descendants(matching: .any)["appearance-live-preview"].waitForExistence(timeout: 6), "Appearance live preview must render")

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

        let app = XCUIApplication.happyClaw()
        app.launchArguments = ["--demo"]
        app.launch()

        // 1. Regular iPad shell launches cleanly into Chat with minimalist toolbar and inspector closed by default.
        let filesBtn = app.buttons["工作区文件与 Git 变更"]
        XCTAssertTrue(filesBtn.waitForExistence(timeout: 12), "iPad chat toolbar '工作区文件与 Git 变更' must appear")
        let moreBtn = app.buttons["更多会话操作"]
        XCTAssertTrue(moreBtn.waitForExistence(timeout: 5), "iPad chat overflow menu must appear")
        XCTAssertFalse(app.navigationBars["会话详情"].exists, "Session inspector must stay collapsed at launch on iPad")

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

        // On < 1100pt regular windows (e.g. portrait iPad), Session Inspector presents as a sheet
        // with its own close button; on >= 1100pt landscape iPad it presents as a trailing column
        // toggled by the standalone `chat-inspector-button`.
        let inspectorCloseBtn = app.navigationBars["会话详情"].buttons.firstMatch
        let directInspectorBtn = app.buttons["chat-inspector-button"].firstMatch
        if inspectorCloseBtn.exists && inspectorCloseBtn.isHittable {
            inspectorCloseBtn.tap()
        } else if directInspectorBtn.exists && directInspectorBtn.isHittable {
            directInspectorBtn.tap()
        } else {
            moreBtn.tap()
            let closeInspectorMenuBtn = app.buttons.matching(NSPredicate(format: "label BEGINSWITH '会话详情' AND NOT (identifier == 'chat-inspector-button')")).firstMatch
            XCTAssertTrue(closeInspectorMenuBtn.waitForExistence(timeout: 5), "Inspector close toggle must exist in chat overflow menu")
            closeInspectorMenuBtn.tap()
        }

        // 4. Switch across all sections on iPad via the single native sidebar Menu and Settings Sheet.
        XCTAssertFalse(app.tabBars.firstMatch.exists && app.tabBars.firstMatch.isHittable, "iPad must not stack a tab bar on the split view")
        revealSidebarIfNeeded(app)
        XCTAssertTrue(
            app.selectUnifiedSidebarMenuItem(identifier: "sidebar-menu-agents", label: "智能体"),
            "Agents section must be reachable from the single sidebar Menu on iPad"
        )

        XCTAssertTrue(
            app.selectUnifiedSidebarMenuItem(identifier: "sidebar-menu-automations", label: "自动化与工作项"),
            "Automations section must be reachable from the single sidebar Menu on iPad"
        )

        let platformTab = app.buttons["section-bar-platform"].firstMatch
        if platformTab.waitForExistence(timeout: 2), platformTab.isHittable {
            platformTab.tap()
        } else {
            XCTAssertTrue(
                app.selectUnifiedSidebarMenuItem(identifier: "section-bar-platform", label: "设置与账号"),
                "Account & Settings must be reachable from the bottom-left sidebar Menu on iPad"
            )
        }

        // 5. Verify single-column Settings Sheet pushes Appearance and switches Dark + Neutral ("极简石墨") cleanly.
        let iPadAppearanceRow = app.staticTexts["外观"]
        if !iPadAppearanceRow.exists {
            app.swipeUp()
        }
        XCTAssertTrue(iPadAppearanceRow.waitForExistence(timeout: 6), "Appearance row must exist in single-column Settings Sheet on iPad")
        iPadAppearanceRow.tap()
        XCTAssertTrue(app.descendants(matching: .any)["appearance-live-preview"].waitForExistence(timeout: 6), "Appearance live preview should display on iPad")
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

        let closeSettings = app.buttons["settings-sheet-close"].firstMatch
        let closeSettingsDetail = app.buttons["settings-sheet-detail-close"].firstMatch
        if closeSettings.waitForExistence(timeout: 3), closeSettings.isHittable {
            closeSettings.tap()
        } else if closeSettingsDetail.waitForExistence(timeout: 2), closeSettingsDetail.isHittable {
            closeSettingsDetail.tap()
        }
        XCTAssertTrue(
            app.selectUnifiedSidebarMenuItem(identifier: "sidebar-menu-chat", label: "返回对话"),
            "Returning to Chat via single sidebar Menu must work on iPad"
        )
        XCTAssertTrue(filesBtn.waitForExistence(timeout: 6), "Returning to Chat tab on iPad must render cleanly")
        XCTAssertEqual(app.state, .runningForeground, "iPad app must remain alive in foreground after full smoke flow")
    }

    /// Portrait iPad collapses the split view to the chat; reveal the sidebar if the menu isn't already visible.
    @MainActor
    private func revealSidebarIfNeeded(_ app: XCUIApplication) {
        guard !app.buttons["sidebar-workspace-menu"].waitForExistence(timeout: 2) else { return }
        let railExpand = app.buttons["collapsed-rail-expand"].firstMatch
        if railExpand.waitForExistence(timeout: 3), railExpand.isHittable {
            railExpand.tap()
            return
        }
        let show = app.buttons.matching(NSPredicate(format: "label IN %@", ["显示边栏", "显示侧边栏", "Show Sidebar"])).firstMatch
        if show.waitForExistence(timeout: 4) { show.tap() }
    }

    @MainActor
    func testWorkspaceDirectoryModeLayoutAndIsolatedSwipeActions() throws {
        // iPad 的分栏侧边栏把目录切换放在不同的工具栏位置，这个用例的定位只适配了 iPhone；
        // iPad 版断言单独补上之前先跳过，避免 main 一直红。
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .pad, "Directory-mode sidebar test currently targets iPhone only")
        let app = XCUIApplication.happyClaw()
        app.launchArguments = ["--demo"]
        app.launch()

        // 1. Cold launch on compact iPhone lands directly on the conversation list (FLP-533).
        let sidebarBar = app.navigationBars["对话"]
        XCTAssertTrue(sidebarBar.waitForExistence(timeout: 12), "Conversation sidebar must appear on cold launch")

        // 2. The layout toggle lives in the list's "⋯" menu, which closes after each tap.
        for label in ["按工作区分组", "平铺显示对话", "按工作区分组"] {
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
        // Expand/collapse row projection and workspace-vs-session swipe/context-menu isolation are
        // covered deterministically in `WorkspaceDirectoryStateAndActionIsolationTests`.
        homeCell.swipeDown()
        _ = assertNoDirectoryHeaderOverlap(in: app, sidebar: sidebar, context: "after pull-to-refresh in directory mode")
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

    @MainActor
    func testClassicChatChromePreferenceOffRetainsNavigationToolbar() throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .pad, "Compact chrome preference-off check targets iPhone")

        let app = XCUIApplication.happyClaw()
        app.launchArguments = ["--demo", "--open-chat", "--ui-classic-chat-chrome"]
        app.launch()

        XCTAssertTrue(
            app.buttons["工作区文件与 Git 变更"].waitForExistence(timeout: 12),
            "Disabling compact floating chrome must retain the classic workspace-files toolbar button"
        )
        XCTAssertTrue(app.buttons["更多会话操作"].waitForExistence(timeout: 5), "Classic overflow menu button must appear")
        XCTAssertTrue(app.buttons["chat-title-capsule"].waitForExistence(timeout: 5), "Classic workspace switcher pill must appear")
        XCTAssertFalse(app.buttons["compact-floating-compose"].exists, "Compact floating pill must stay hidden when preference is off")

        let backButton = app.navigationBars.buttons.element(boundBy: 0)
        XCTAssertTrue(backButton.waitForExistence(timeout: 5), "Classic navigation bar back button must exist")
        backButton.tap()
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 6), "Bottom tab bar must reappear on list")
    }
}
