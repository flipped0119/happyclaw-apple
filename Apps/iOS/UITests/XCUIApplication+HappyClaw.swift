import XCTest

extension XCUIApplication {
    /// The app under test. Use this instead of `XCUIApplication()`: it keeps the app's console off xcodebuild's
    /// terminal, whose slow reads on a busy runner stall UI queries until they time out (#248).
    static func happyClaw() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["HC_UITEST_SILENCE_CONSOLE"] = "1"
        return app
    }
}
