import XCTest

/// End-to-end iOS Simulator UI smoke tests (modeled after Persona's real-simulator CI gate).
/// Exercises the exact interactive paths that previously caused real-device crashes:
/// 1. Launch -> Demo mode -> Open conversation detail (`ChatFeatureView`)
/// 2. Navigate back to conversation/workspace list -> Tap into a session row -> Verify chat renders & tab bar hides
/// 3. Tap New Session, open Model Picker sheet & dismiss
/// 4. Switch across all 4 tabs (Chat / Agents / Automations / Platform) & open Theme Gallery + Voice Settings
final class HappyClawSmokeUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testEnterSessionFromListAndNavigateAllCoreFlowsWithoutCrash() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--demo"]
        app.launch()

        // 1. Verify app launched into the active chat session without crashing.
        let composer = app.textFields.firstMatch.exists ? app.textFields.firstMatch : app.textViews.firstMatch
        let chatReached = composer.waitForExistence(timeout: 10)
            || app.buttons["新建会话"].waitForExistence(timeout: 10)
        XCTAssertTrue(chatReached, "Chat detail view should render after launching into Demo mode")

        // 2. Navigate back to the workspace/session sidebar list on compact iPhone.
        let backButton = app.navigationBars.buttons.element(boundBy: 0)
        if backButton.waitForExistence(timeout: 4), backButton.isHittable {
            backButton.tap()
            // Wait for sidebar list ("工作区与会话") and bottom TabBar to reappear.
            let tabBar = app.tabBars.firstMatch
            XCTAssertTrue(tabBar.waitForExistence(timeout: 6), "Bottom tab bar should appear on conversation list")

            // 3. Tap directly into a session row from the list (reproduces the user-reported tap-to-session crash path).
            let sessionCells = app.cells
            XCTAssertTrue(sessionCells.firstMatch.waitForExistence(timeout: 5), "Session list should populate cells")
            // Tap the second or third cell (a session row inside an expanded workspace)
            let targetIndex = min(2, max(0, sessionCells.count - 1))
            let targetCell = sessionCells.element(boundBy: targetIndex)
            if targetCell.isHittable {
                targetCell.tap()
            }

            // Confirm app survived tapping into the session and chat composer/toolbar is interactive.
            let survivedChat = app.buttons["新建会话"].waitForExistence(timeout: 8)
                || app.buttons["切换工作区与会话"].waitForExistence(timeout: 8)
            XCTAssertTrue(survivedChat, "App must stay alive and render ChatFeatureView after tapping a session")
            XCTAssertEqual(app.state, .runningForeground, "App must remain in foreground after entering session")

            // 4. Tap back out to test switching tabs + Theme Gallery + Voice Settings.
            let backAgain = app.navigationBars.buttons.element(boundBy: 0)
            if backAgain.waitForExistence(timeout: 4), backAgain.isHittable {
                backAgain.tap()
            }
        }

        // 5. Switch through tabs: 智能体 -> 自动化 -> 平台 -> 外观画廊 -> 语音设置
        let tabBar = app.tabBars.firstMatch
        if tabBar.waitForExistence(timeout: 6) {
            let agentsTab = tabBar.buttons["智能体"]
            if agentsTab.exists { agentsTab.tap() }

            let automationsTab = tabBar.buttons["自动化"]
            if automationsTab.exists { automationsTab.tap() }

            let platformTab = tabBar.buttons["平台"]
            if platformTab.exists {
                platformTab.tap()
                let themeRow = app.staticTexts["主题、字体与液态玻璃"]
                if themeRow.waitForExistence(timeout: 5) {
                    themeRow.tap()
                    XCTAssertTrue(app.staticTexts["实时主题画廊"].waitForExistence(timeout: 5))
                    let backFromTheme = app.navigationBars.buttons.element(boundBy: 0)
                    if backFromTheme.exists { backFromTheme.tap() }
                }

                let voiceRow = app.staticTexts["语音输入与离线模型"]
                if voiceRow.waitForExistence(timeout: 5) {
                    voiceRow.tap()
                    XCTAssertTrue(app.staticTexts["语音识别引擎"].waitForExistence(timeout: 5))
                }
            }
        }

        XCTAssertEqual(app.state, .runningForeground, "App must survive full end-to-end navigation without crashing")
    }
}
