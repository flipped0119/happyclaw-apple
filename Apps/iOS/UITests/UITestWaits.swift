import XCTest

/// Shared condition waits for the UI tests: short timeouts that end as soon as the condition holds,
/// instead of fixed sleeps or one long wait.
enum UITestWaits {
    private static var backgrounded: NSPredicate {
        NSPredicate(
            format: "state == %@ OR state == %@",
            NSNumber(value: XCUIApplication.State.runningBackground.rawValue),
            NSNumber(value: XCUIApplication.State.runningBackgroundSuspended.rawValue)
        )
    }

    @MainActor
    static func waitForBackground(_ app: XCUIApplication, timeout: TimeInterval = 6) -> Bool {
        // XCTWaiter 推进运行循环，确保能收到 app.state 的变化。
        XCTWaiter().wait(
            for: [XCTNSPredicateExpectation(predicate: backgrounded, object: app)],
            timeout: timeout
        ) == .completed
    }

    /// 按 Home 并等待系统报告 App 已进入后台；模拟器漏掉按键时短暂等待后重试。
    /// 模拟器上 Home 全部无效时（iPad 偶发吞键，#181、#209），兜底切到系统「设置」进后台：
    /// 不终止被测 App，也不修改系统设置；回前台仍由调用方 `app.activate()`。
    @MainActor
    @discardableResult
    static func sendToBackground(_ app: XCUIApplication, attempts: Int = 3, timeout: TimeInterval = 6) -> Bool {
        for attempt in 1...attempts {
            if app.state == .runningForeground || attempt == 1 {
                XCUIDevice.shared.press(.home)
            }
            if waitForBackground(app, timeout: timeout) { return true }
            print("sendToBackground: attempt \(attempt) left the app in state \(app.state.rawValue)")
        }
        #if targetEnvironment(simulator)
        if app.state == .runningForeground {
            print("sendToBackground: Home ignored \(attempts)x; falling back to activating Settings (#209)")
            XCUIApplication(bundleIdentifier: "com.apple.Preferences").activate()
            if waitForBackground(app, timeout: timeout) { return true }
            print("sendToBackground: Settings fallback left the app in state \(app.state.rawValue)")
        }
        #endif
        return app.state == .runningBackground || app.state == .runningBackgroundSuspended
    }

    /// Polls `condition` until it holds or `timeout` passes, spinning the run loop between checks.
    @MainActor
    static func until(timeout: TimeInterval = 8, interval: TimeInterval = 0.25, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(interval))
        } while Date() < deadline
        return condition()
    }
}
