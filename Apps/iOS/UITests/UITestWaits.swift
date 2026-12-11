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
