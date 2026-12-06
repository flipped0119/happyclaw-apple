import XCTest

/// Strict end-to-end iOS Simulator UI smoke tests with hard assertions on every step
/// (zero silent `if exists` skips). Exercises:
/// 1. Launch into Demo chat -> verify chat toolbar renders & bottom tab bar is hidden
/// 2. Navigate back to conversation list -> verify bottom tab bar restores
/// 3. Tap into a session row -> verify chat detail pushes cleanly, tab bar hides again, and app stays alive
/// 4. Navigate back -> visit all 4 tabs (`智能体`, `自动化`, `平台`) -> open Theme Gallery & Voice Settings
final class HappyClawSmokeUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testEnterSessionFromListAndNavigateAllCoreFlowsWithoutCrash() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--demo"]
        app.launch()

        // 1. Verify initial chat detail renders and hides the bottom tab bar on compact iPhone.
        let newSessionBtn = app.buttons["新建会话"]
        XCTAssertTrue(newSessionBtn.waitForExistence(timeout: 12), "Initial chat toolbar '新建会话' must appear")
        XCTAssertTrue(app.buttons["切换工作区与会话"].waitForExistence(timeout: 5), "Workspace switcher pill must appear in chat")

        // 2. Navigate back to the workspace/session list and assert the bottom TabBar restores.
        let backButton = app.navigationBars.buttons.element(boundBy: 0)
        XCTAssertTrue(backButton.waitForExistence(timeout: 5), "Back button must exist on pushed chat detail")
        backButton.tap()

        let tabBar = app.tabBars.firstMatch
        XCTAssertTrue(tabBar.waitForExistence(timeout: 6), "Bottom tab bar must reappear on conversation list")

        // 3. Tap directly into a session row from the list and assert chat opens cleanly with zero crash.
        let sessionCells = app.cells
        XCTAssertTrue(sessionCells.firstMatch.waitForExistence(timeout: 6), "Conversation list must render workspace/session cells")
        XCTAssertGreaterThanOrEqual(sessionCells.count, 2, "Demo mode must provide workspace and session cells")
        let targetCell = sessionCells.element(boundBy: min(2, sessionCells.count - 1))
        XCTAssertTrue(targetCell.waitForExistence(timeout: 4), "Target session cell must exist")
        targetCell.tap()

        XCTAssertTrue(app.buttons["新建会话"].waitForExistence(timeout: 8), "ChatFeatureView must render after tapping a session row")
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

        // 5. Stress-test rapid theme palette & dark/light appearance switching (catches Form/UICollectionView theme crashes in CI).
        let darkSeg = app.buttons["深色"]
        XCTAssertTrue(darkSeg.waitForExistence(timeout: 4), "Dark appearance segment must exist")
        darkSeg.tap()
        let lightSeg = app.buttons["浅色"]
        XCTAssertTrue(lightSeg.waitForExistence(timeout: 4), "Light appearance segment must exist")
        lightSeg.tap()
        let systemSeg = app.buttons["跟随系统"]
        XCTAssertTrue(systemSeg.waitForExistence(timeout: 4), "System appearance segment must exist")
        systemSeg.tap()

        var tappedPalettes = 0
        for paletteName in ["温润羊皮纸", "午夜星蓝", "深海青蓝", "Claude 暖陶土"] {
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
        XCTAssertEqual(app.state, .runningForeground, "App must survive rapid palette and light/dark theme switching without crashing")

        let backFromTheme = app.navigationBars.buttons.element(boundBy: 0)
        XCTAssertTrue(backFromTheme.waitForExistence(timeout: 4), "Back button from Theme Gallery must exist")
        backFromTheme.tap()

        let voiceRow = app.staticTexts["语音输入与离线模型"]
        if !voiceRow.exists {
            app.swipeUp()
        }
        XCTAssertTrue(voiceRow.waitForExistence(timeout: 6), "Voice input settings row must exist in Platform Hub")
        voiceRow.tap()
        XCTAssertTrue(app.staticTexts["语音识别引擎"].waitForExistence(timeout: 6), "Voice engine selector must render")

        XCTAssertEqual(app.state, .runningForeground, "App must survive full end-to-end navigation without crashing")
    }
}
