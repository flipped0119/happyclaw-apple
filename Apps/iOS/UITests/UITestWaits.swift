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

    /// Presses Home and waits until the system reports the app in the background. A Home press the
    /// simulator swallows (seen on iPad after an edge swipe, #181) is retried up to twice with short
    /// waits rather than one long wait. Returns whether the app reached the background.
    @MainActor
    @discardableResult
    static func sendToBackground(_ app: XCUIApplication, attempts: Int = 3, timeout: TimeInterval = 6) -> Bool {
        for attempt in 1...attempts {
            if app.state == .runningForeground || attempt == 1 {
                XCUIDevice.shared.press(.home)
            }
            // `XCTWaiter` spins the run loop, which is what delivers `app.state` updates.
            let result = XCTWaiter().wait(
                for: [XCTNSPredicateExpectation(predicate: backgrounded, object: app)],
                timeout: timeout
            )
            if result == .completed { return true }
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
