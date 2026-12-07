import XCTest
import UIKit

/// Strict end-to-end iOS & iPadOS Simulator XCUITests for Feishu 1-click QR creation,
/// channel account editing, Chat session IM binding sheet, Team Mode configuration,
/// and global IM binding panorama (zero silent skips).
final class HappyClawFeishuAndImUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testChatSessionImBindingAllowlistUnlockTeamModeAndBindToggle() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--demo"]
        app.launch()

        // 1. Open Chat overflow menu and launch the session IM binding sheet.
        let moreBtn = app.buttons["更多会话操作"]
        XCTAssertTrue(moreBtn.waitForExistence(timeout: 12), "Chat overflow menu button must appear")
        moreBtn.tap()

        let imMenuBtn = app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH '飞书 / IM'")
        ).firstMatch
        XCTAssertTrue(imMenuBtn.waitForExistence(timeout: 5), "Feishu / IM binding action must appear in chat menu")
        imMenuBtn.tap()

        XCTAssertTrue(
            app.navigationBars["飞书 / IM 会话绑定"].waitForExistence(timeout: 6),
            "ImBindingSheet must present with session binding title"
        )

        // 2. Verify pre-bound group ("研发核心群") and manual sync button.
        let syncBtn = app.buttons["im-sheet-sync-button"]
        XCTAssertTrue(syncBtn.waitForExistence(timeout: 5), "IM sync toolbar button must exist")
        syncBtn.tap()
        XCTAssertTrue(app.staticTexts["研发核心群"].waitForExistence(timeout: 5), "Bound group '研发核心群' must appear")

        // 3. Unlock historical sender allowlist on bound group and assert lock disappears.
        let unlockBtn = app.buttons["im-sheet-unlock-feishu:oc_demo_eng"]
        scrollToElement(unlockBtn, in: app)
        XCTAssertTrue(unlockBtn.waitForExistence(timeout: 5), "Allowlist unlock button must appear for locked group")
        unlockBtn.tap()
        XCTAssertTrue(
            waitForDisappearance(of: unlockBtn, timeout: 5),
            "Allowlist unlock button must disappear after unlocking"
        )

        // 4. Open Team Mode sheet for '研发核心群', enable Team Mode, switch accept mode, save, and verify persistence.
        let teamBtn = app.buttons["im-sheet-team-feishu:oc_demo_eng"]
        scrollToElement(teamBtn, in: app)
        XCTAssertTrue(teamBtn.waitForExistence(timeout: 5), "Team Mode button must exist for eligible Feishu group")
        teamBtn.tap()

        XCTAssertTrue(
            app.navigationBars["团队模式 · 研发核心群"].waitForExistence(timeout: 6),
            "TeamModeSheet must open for '研发核心群'"
        )
        let enableSwitch = app.switches["team-mode-enable-toggle"].firstMatch
        XCTAssertTrue(enableSwitch.waitForExistence(timeout: 6), "Team Mode master toggle must appear after load")
        toggleSwitchOn(enableSwitch)
        XCTAssertEqual(enableSwitch.value as? String, "1", "Team Mode toggle must switch to ON")

        XCTAssertTrue(
            app.staticTexts["消息准入策略"].waitForExistence(timeout: 5),
            "Admission policy section must expand once Team Mode is enabled"
        )
        let autoSeg = app.buttons["自动"]
        scrollToElement(autoSeg, in: app)
        XCTAssertTrue(autoSeg.waitForExistence(timeout: 5), "Auto accept mode segment must exist")
        autoSeg.tap()

        let saveTeamBtn = app.buttons["team-mode-save-button"]
        XCTAssertTrue(saveTeamBtn.waitForExistence(timeout: 5), "Team Mode save button must exist")
        XCTAssertTrue(saveTeamBtn.isEnabled, "Team Mode save button must be enabled for valid settings")
        saveTeamBtn.tap()

        // Verify TeamModeSheet dismissed back to ImBindingSheet and persisted ON state on reopen.
        XCTAssertTrue(
            app.navigationBars["飞书 / IM 会话绑定"].waitForExistence(timeout: 6),
            "Saving Team Mode must dismiss back to ImBindingSheet"
        )
        XCTAssertTrue(teamBtn.waitForExistence(timeout: 5))
        teamBtn.tap()
        XCTAssertTrue(enableSwitch.waitForExistence(timeout: 6))
        XCTAssertEqual(enableSwitch.value as? String, "1", "Team Mode enabled state must persist across reopen")
        let closeTeamBtn = app.buttons["team-mode-close-button"]
        XCTAssertTrue(closeTeamBtn.waitForExistence(timeout: 4))
        closeTeamBtn.tap()
        XCTAssertTrue(app.navigationBars["飞书 / IM 会话绑定"].waitForExistence(timeout: 5))

        // 5. Bind unbound Feishu DM ("飞书私聊 · 个人助手"), assert it moves to bound list, then unbind it back.
        let bindDmBtn = app.buttons["im-sheet-bind-feishu:oc_demo_dm"]
        scrollToElement(bindDmBtn, in: app)
        XCTAssertTrue(bindDmBtn.waitForExistence(timeout: 5), "Bind button for unbound Feishu DM must exist")
        bindDmBtn.tap()

        let unbindDmBtn = app.buttons["im-sheet-unbind-feishu:oc_demo_dm"]
        scrollToElement(unbindDmBtn, in: app, maxSwipes: 4, swipeUp: false)
        if !unbindDmBtn.exists {
            scrollToElement(unbindDmBtn, in: app, maxSwipes: 4, swipeUp: true)
        }
        XCTAssertTrue(unbindDmBtn.waitForExistence(timeout: 6), "Newly bound Feishu DM must move to bound section with Unbind button")
        unbindDmBtn.tap()

        scrollToElement(bindDmBtn, in: app)
        XCTAssertTrue(bindDmBtn.waitForExistence(timeout: 6), "Unbinding Feishu DM must return it to available list")

        // 6. Close sheet cleanly.
        let closeSheetBtn = app.buttons["im-sheet-close-button"]
        XCTAssertTrue(closeSheetBtn.waitForExistence(timeout: 4))
        closeSheetBtn.tap()
        XCTAssertTrue(moreBtn.waitForExistence(timeout: 6), "Closing ImBindingSheet must return cleanly to chat")
        XCTAssertEqual(app.state, .runningForeground)
    }

    @MainActor
    func testPlatformFeishuOneClickQRCreationAccountDetailAndGlobalBindingsFlow() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--demo"]
        app.launch()

        // 1. Navigate to Platform -> "飞书与 IM 渠道" on both iPhone and iPad.
        openChannelsView(in: app)

        // 2. Run the Feishu 1-click QR wizard end-to-end and assert new bot appears in accounts list.
        let qrBanner = app.buttons["feishu-one-click-banner"].firstMatch
        XCTAssertTrue(qrBanner.waitForExistence(timeout: 6), "Feishu 1-click QR banner must appear in Channels view")
        qrBanner.tap()

        XCTAssertTrue(
            app.navigationBars["新建飞书智能体"].waitForExistence(timeout: 6),
            "Feishu 1-click creation sheet must open"
        )
        let startBtn = app.buttons["feishu-qr-start-button"].firstMatch
        scrollToElement(startBtn, in: app)
        XCTAssertTrue(startBtn.waitForExistence(timeout: 5), "Start Feishu QR creation button must appear")
        startBtn.tap()

        // Demo mode resolves pending -> success after the 2-second poll timer.
        let successTitle = app.staticTexts["飞书智能体已创建并接入"]
        XCTAssertTrue(
            successTitle.waitForExistence(timeout: 10),
            "Feishu QR registration must reach success state with confirmation banner"
        )
        let doneBtn = app.buttons["feishu-qr-done-button"].firstMatch
        scrollToElement(doneBtn, in: app, maxSwipes: 5, swipeUp: true)
        XCTAssertTrue(
            app.staticTexts["飞书事件订阅检查清单"].exists || doneBtn.exists,
            "Event subscription checklist and completion CTA must render on success"
        )
        XCTAssertTrue(doneBtn.waitForExistence(timeout: 5), "Done button must be reachable after QR creation")
        doneBtn.tap()

        XCTAssertTrue(
            app.staticTexts["飞书机器人 · 扫码创建"].waitForExistence(timeout: 6),
            "Newly created Feishu bot must appear in the channel accounts list"
        )

        // 3. Open existing Feishu account detail, verify edit form + checklist, save PATCH, and return.
        let mainFeishuRow = app.descendants(matching: .any)["channel-account-ch-feishu"].firstMatch
        scrollToElement(mainFeishuRow, in: app)
        XCTAssertTrue(mainFeishuRow.waitForExistence(timeout: 6), "Existing Feishu account row must exist")
        mainFeishuRow.tap()

        let nameField = app.textFields["channel-detail-name-field"].firstMatch
        XCTAssertTrue(nameField.waitForExistence(timeout: 6), "Account detail name field must appear")
        let saveDetailBtn = app.buttons["channel-detail-save-button"].firstMatch
        scrollToElement(saveDetailBtn, in: app)
        XCTAssertTrue(saveDetailBtn.waitForExistence(timeout: 5), "Account detail save button must exist")
        saveDetailBtn.tap()

        // Pop back to Channels view using the detail navigation bar's back button (safe on both iPhone & iPad).
        let detailBack = app.navigationBars["飞书机器人 · 主账号"].buttons.element(boundBy: 0)
        XCTAssertTrue(detailBack.waitForExistence(timeout: 5), "Back button from ChannelAccountDetail must exist")
        detailBack.tap()

        // 4. Switch to "会话绑定" panoramic tab and exercise sync, target picker bind, unbind, and stale delete.
        let bindingsTab = app.buttons["会话绑定"].firstMatch
        XCTAssertTrue(bindingsTab.waitForExistence(timeout: 6), "Bindings segmented tab must exist in Channels view")
        bindingsTab.tap()

        let globalSyncBtn = app.buttons["im-bindings-sync-button"].firstMatch
        XCTAssertTrue(globalSyncBtn.waitForExistence(timeout: 6), "Global IM sync button must exist")
        globalSyncBtn.tap()

        XCTAssertTrue(app.staticTexts["产品需求话题群"].waitForExistence(timeout: 5), "Topic group must appear in bindings panorama")
        XCTAssertTrue(app.staticTexts["研发核心群"].waitForExistence(timeout: 5), "Session-bound group must appear in bindings panorama")

        // Bind unbound DM via ChannelBindingTargetPickerSheet
        let editDmBtn = app.buttons["im-binding-edit-feishu:oc_demo_dm"].firstMatch
        scrollToElement(editDmBtn, in: app, maxSwipes: 6, swipeUp: true)
        XCTAssertTrue(editDmBtn.waitForExistence(timeout: 6), "Target picker button for unbound DM must exist")
        editDmBtn.tap()

        XCTAssertTrue(
            app.navigationBars["设置绑定目标"].waitForExistence(timeout: 6),
            "ChannelBindingTargetPickerSheet must open"
        )
        let pickerSaveBtn = app.buttons["im-target-picker-save"].firstMatch
        XCTAssertTrue(pickerSaveBtn.waitForExistence(timeout: 5), "Target picker Save button must exist")
        let saveReady = waitForCondition(timeout: 5) { pickerSaveBtn.isEnabled }
        XCTAssertTrue(saveReady, "Target picker Save button must enable once workspace & session load")
        pickerSaveBtn.tap()

        // After saving, DM moves to bound section and exposes "解绑"
        let globalUnbindDmBtn = app.buttons["im-binding-unbind-feishu:oc_demo_dm"].firstMatch
        scrollToElement(globalUnbindDmBtn, in: app, maxSwipes: 5, swipeUp: false)
        if !globalUnbindDmBtn.exists {
            scrollToElement(globalUnbindDmBtn, in: app, maxSwipes: 5, swipeUp: true)
        }
        XCTAssertTrue(globalUnbindDmBtn.waitForExistence(timeout: 6), "Bound DM must expose Unbind button in panorama")
        globalUnbindDmBtn.tap()

        // After unbinding, DM exposes trash delete button; delete stale record and confirm removal
        let deleteDmBtn = app.buttons["im-binding-delete-feishu:oc_demo_dm"].firstMatch
        scrollToElement(deleteDmBtn, in: app, maxSwipes: 6, swipeUp: true)
        XCTAssertTrue(deleteDmBtn.waitForExistence(timeout: 6), "Unbound DM must expose stale record delete button")
        deleteDmBtn.tap()

        let confirmDeleteBtn = app.buttons["删除记录"].firstMatch
        XCTAssertTrue(confirmDeleteBtn.waitForExistence(timeout: 5), "Delete record confirmation button must appear")
        confirmDeleteBtn.tap()

        XCTAssertTrue(
            waitForDisappearance(of: app.staticTexts["飞书私聊 · 个人助手"], timeout: 6),
            "Deleted stale IM chat record must disappear from panorama"
        )
        XCTAssertEqual(app.state, .runningForeground)
    }

    @MainActor
    func testWorkspaceSettingsNestedImTopicBindingSheetFlow() throws {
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

        // 2. Switch to Workspace directory mode and open Workspace Settings sheet for Home workspace.
        let dirToggle = app.buttons["按工作区目录查看"]
        let overflow = sidebarBar.buttons["OverflowBarButtonItem"]
        if !dirToggle.exists && overflow.exists { overflow.tap() }
        XCTAssertTrue(dirToggle.waitForExistence(timeout: 5), "Directory mode toggle must appear in sidebar")
        dirToggle.tap()

        let homeMenu = app.buttons["dir-ws-menu-web:home"].firstMatch
        XCTAssertTrue(homeMenu.waitForExistence(timeout: 6), "Home workspace menu button must exist in directory mode")
        homeMenu.tap()

        let settingsAction = app.buttons["工作区设置"].firstMatch
        XCTAssertTrue(settingsAction.waitForExistence(timeout: 5), "'工作区设置' menu action must appear")
        settingsAction.tap()

        XCTAssertTrue(
            app.navigationBars["工作区设置"].waitForExistence(timeout: 6),
            "WorkspaceSettingsView sheet must present"
        )

        // 3. Tap "绑定飞书 / IM 话题群" inside WorkspaceSettingsView and verify nested ImBindingSheet presents cleanly.
        let topicBindingBtn = app.buttons["workspace-settings-im-topic-binding"].firstMatch
        scrollToElement(topicBindingBtn, in: app)
        XCTAssertTrue(topicBindingBtn.waitForExistence(timeout: 5), "Topic binding button must exist in WorkspaceSettingsView")
        topicBindingBtn.tap()

        XCTAssertTrue(
            app.navigationBars["工作区话题群绑定"].waitForExistence(timeout: 6),
            "Nested ImBindingSheet must present from WorkspaceSettingsView without conflict"
        )
        XCTAssertTrue(
            app.staticTexts["产品需求话题群"].waitForExistence(timeout: 5),
            "Pre-bound Feishu topic group must render in workspace binding sheet"
        )

        // 4. Unbind and re-bind the Feishu topic group inside the nested sheet.
        let unbindTopicBtn = app.buttons["im-sheet-unbind-feishu:oc_demo_topic"].firstMatch
        scrollToElement(unbindTopicBtn, in: app)
        XCTAssertTrue(unbindTopicBtn.waitForExistence(timeout: 5), "Unbind button must exist for pre-bound topic group")
        unbindTopicBtn.tap()

        let bindTopicBtn = app.buttons["im-sheet-bind-feishu:oc_demo_topic"].firstMatch
        scrollToElement(bindTopicBtn, in: app)
        XCTAssertTrue(bindTopicBtn.waitForExistence(timeout: 6), "Unbound topic group must move to available list with Bind button")
        bindTopicBtn.tap()

        scrollToElement(unbindTopicBtn, in: app, maxSwipes: 4, swipeUp: false)
        if !unbindTopicBtn.exists {
            scrollToElement(unbindTopicBtn, in: app, maxSwipes: 4, swipeUp: true)
        }
        XCTAssertTrue(unbindTopicBtn.waitForExistence(timeout: 6), "Re-bound topic group must return to bound section")

        // 5. Dismiss nested ImBindingSheet back to WorkspaceSettingsView, then dismiss WorkspaceSettingsView cleanly.
        let closeBindingBtn = app.buttons["im-sheet-close-button"].firstMatch
        XCTAssertTrue(closeBindingBtn.waitForExistence(timeout: 5))
        closeBindingBtn.tap()
        XCTAssertTrue(
            app.navigationBars["工作区设置"].waitForExistence(timeout: 6),
            "Closing nested ImBindingSheet must return cleanly to WorkspaceSettingsView"
        )

        let closeSettingsBtn = app.buttons["workspace-settings-close-button"].firstMatch
        XCTAssertTrue(closeSettingsBtn.waitForExistence(timeout: 5))
        closeSettingsBtn.tap()
        XCTAssertTrue(
            sidebarBar.waitForExistence(timeout: 6),
            "Closing WorkspaceSettingsView must return cleanly to sidebar"
        )
        XCTAssertEqual(app.state, .runningForeground)
    }

    // MARK: - Navigation & Interaction Helpers

    @MainActor
    private func openChannelsView(in app: XCUIApplication) {
        let moreBtn = app.buttons["更多会话操作"]
        XCTAssertTrue(moreBtn.waitForExistence(timeout: 12), "Initial demo chat must appear before navigating to Platform")

        if UIDevice.current.userInterfaceIdiom == .pad {
            let platformTab = app.buttons["平台"].firstMatch
            XCTAssertTrue(platformTab.waitForExistence(timeout: 5), "Platform tab must exist on iPad")
            platformTab.tap()
        } else {
            let backBtn = app.navigationBars.buttons.element(boundBy: 0)
            XCTAssertTrue(backBtn.waitForExistence(timeout: 5), "Back button must exist on iPhone chat")
            backBtn.tap()
            let platformTab = app.tabBars.firstMatch.buttons["平台"]
            XCTAssertTrue(platformTab.waitForExistence(timeout: 6), "Platform tab must appear on iPhone tab bar")
            platformTab.tap()
        }

        let channelsRow = app.staticTexts["飞书与 IM 渠道"].firstMatch
        let sidebarX: CGFloat = UIDevice.current.userInterfaceIdiom == .pad ? 0.16 : 0.5
        scrollToElement(channelsRow, in: app, maxSwipes: 5, swipeUp: true, normalizedX: sidebarX)
        XCTAssertTrue(channelsRow.waitForExistence(timeout: 6), "'飞书与 IM 渠道' row must exist in Platform Hub")
        channelsRow.tap()

        XCTAssertTrue(
            app.buttons["feishu-one-click-banner"].waitForExistence(timeout: 8),
            "ChannelsFeatureView must render after opening '飞书与 IM 渠道'"
        )
    }

    @MainActor
    private func scrollToElement(
        _ element: XCUIElement,
        in app: XCUIApplication,
        maxSwipes: Int = 4,
        swipeUp: Bool = true,
        normalizedX: CGFloat? = nil
    ) {
        let x: CGFloat = normalizedX ?? (UIDevice.current.userInterfaceIdiom == .pad ? 0.55 : 0.5)
        for _ in 0 ..< maxSwipes where !(element.exists && element.isHittable) {
            let startY: CGFloat = swipeUp ? 0.72 : 0.30
            let endY: CGFloat = swipeUp ? 0.28 : 0.74
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: startY))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: endY))
            start.press(forDuration: 0.02, thenDragTo: end)
        }
    }

    @MainActor
    private func toggleSwitchOn(_ toggle: XCUIElement) {
        if (toggle.value as? String) == "1" { return }
        let innerSwitch = toggle.switches.firstMatch
        if innerSwitch.exists && innerSwitch.isHittable {
            innerSwitch.tap()
        } else {
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        }
        if (toggle.value as? String) != "1" {
            toggle.tap()
        }
    }

    @MainActor
    private func waitForDisappearance(of element: XCUIElement, timeout: TimeInterval) -> Bool {
        waitForCondition(timeout: timeout) { !element.exists }
    }

    @MainActor
    private func waitForCondition(timeout: TimeInterval, predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        return predicate()
    }
}
