import XCTest

extension XCUIApplication {
    /// The app under test. Use this instead of `XCUIApplication()`: it keeps the app's console off xcodebuild's
    /// terminal, whose slow reads on a busy runner stall UI queries until they time out (#248).
    static func happyClaw() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["HC_UITEST_SILENCE_CONSOLE"] = "1"
        return app
    }

    /// Any top chrome anchor proving `ChatFeatureView` is rendered, across both the default
    /// compact floating corner chrome on iPhone and the classic navigation toolbar on iPad /
    /// preference-off iPhone.
    @MainActor
    var chatChromeAnchor: XCUIElement {
        descendants(matching: .any).matching(
            NSPredicate(
                format: "identifier IN %@ OR label == %@",
                ["chat-files-button", "compact-floating-top-capsule", "compact-floating-context"],
                "工作区文件与 Git 变更"
            )
        ).firstMatch
    }

    /// Back button from `ChatFeatureView` to the conversation list: uses the floating top-left
    /// capsule's back button when compact floating chrome is active, falling back to the standard
    /// navigation bar back button otherwise.
    @MainActor
    var chatBackButton: XCUIElement {
        let compactBack = buttons["compact-floating-back"].firstMatch
        if compactBack.exists {
            return compactBack
        }
        let navBack = navigationBars.buttons.element(boundBy: 0)
        if navBack.exists {
            return navBack
        }
        return buttons.matching(
            NSPredicate(format: "identifier == 'compact-floating-back' OR label == '返回会话列表'")
        ).firstMatch
    }

    /// Waits for either the floating back button or a navigation bar back button to appear and returns it.
    @MainActor
    func waitForChatBackButton(timeout: TimeInterval = 10) -> XCUIElement {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let compactBack = buttons["compact-floating-back"].firstMatch
            if compactBack.exists { return compactBack }
            let navBack = navigationBars.buttons.element(boundBy: 0)
            if navBack.exists { return navBack }
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        }
        let compactBack = buttons["compact-floating-back"].firstMatch
        return compactBack.exists ? compactBack : navigationBars.buttons.element(boundBy: 0)
    }

    /// Direct inspector button: toolbar info button on regular / classic chrome, or context usage
    /// ring button inside the compact floating top-left capsule on iPhone.
    @MainActor
    var chatDirectInspectorButton: XCUIElement {
        buttons.matching(
            NSPredicate(format: "identifier IN %@", ["chat-inspector-button", "compact-floating-context"])
        ).firstMatch
    }

    /// Expands the compact floating bottom-right composer pill when collapsed so `chat-composer-input`
    /// is mounted and ready for typing.
    @MainActor
    func expandCompactComposerIfNeeded(timeout: TimeInterval = 5) {
        let inputPredicate = NSPredicate(format: "identifier == 'chat-composer-input'")
        if textViews.matching(inputPredicate).firstMatch.exists
            || textFields.matching(inputPredicate).firstMatch.exists {
            return
        }
        let composeButton = buttons["compact-floating-compose"].firstMatch
        if composeButton.waitForExistence(timeout: timeout) {
            composeButton.tap()
            _ = descendants(matching: .any).matching(inputPredicate).firstMatch.waitForExistence(timeout: timeout)
        }
    }

    /// Opens the single native sidebar section `Menu` (`sidebar-workspace-menu`) and taps the item
    /// matching `identifier` or `label`.
    @MainActor
    @discardableResult
    func selectUnifiedSidebarMenuItem(
        identifier: String,
        label: String,
        timeout: TimeInterval = 5
    ) -> Bool {
        let menuTrigger = buttons["sidebar-workspace-menu"].firstMatch
        guard menuTrigger.waitForExistence(timeout: timeout) else { return false }
        menuTrigger.tap()
        let item = buttons.matching(
            NSPredicate(format: "identifier == %@ OR label == %@", identifier, label)
        ).firstMatch
        guard item.waitForExistence(timeout: timeout) else { return false }
        item.tap()
        return true
    }
}
