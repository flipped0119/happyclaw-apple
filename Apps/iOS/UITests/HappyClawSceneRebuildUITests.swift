import XCTest
import UIKit

/// "回前台整屏空白": the scene comes back with content after the system discarded it, and after a
/// long stay in the background.
///
/// Two ways the system takes a backgrounded app's UI away:
/// - It discards the scene while the process lives on (iPad with other scenes, or memory
///   pressure) and builds the UI again when the user comes back. `--debug-rebuild-scene-after-
///   background` (DEBUG) does that on every return: the scene's view tree and window store are
///   thrown away and built again in the same window.
/// - It kills the process (jetsam) and the next tap is a cold launch. `testColdRelaunch…`
///   terminates the app in the background and launches it again.
///
/// Every check requires content twice: in the accessibility tree (a chat message, a session row
/// or the tab bar inside the window) and in the pixels of the window, because a laid-out view
/// can stay in the tree while nothing is drawn.
final class HappyClawSceneRebuildUITests: XCTestCase {
    private static let discardArg = "--debug-rebuild-scene-after-background"
    private static let baseArgs = ["--demo", "--open-chat", "--demo-long-history=400", "--reset-read-anchors", "--demo-live-resume"]

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testDiscardedSceneComesBackWithContent() throws {
        let app = launch(Self.baseArgs + [Self.discardArg])
        assertChatVisible(app, "Before backgrounding")
        for trip in 1...2 {
            background(app)
            // Replaces a fixed 2 s dwell: returns once iOS suspends the app, otherwise still dwells 3 s.
            _ = app.wait(for: .runningBackgroundSuspended, timeout: 3)
            captureAppSwitcher("Switcher before the scene is rebuilt \(trip)")
            resume(app)
            assertContentVisible(app, "After the scene was rebuilt (\(trip))")
            assertPixelsVisible(app, "After the scene was rebuilt (\(trip))")
            XCTAssertTrue(waitUntil { sceneCount(app) == trip + 1 },
                          "Trip \(trip) must come back in a new scene (scene-count=\(sceneCount(app)))")
        }
    }

    /// The control for the test above: the same trips with the scene kept, so a blank window
    /// here comes from the return itself, not from the rebuild.
    @MainActor
    func testPlainResumeDrawsContent() throws {
        let app = launch(Self.baseArgs)
        assertChatVisible(app, "Before backgrounding")
        for trip in 1...4 {
            background(app)
            // Replaces a fixed 2 s dwell: returns once iOS suspends the app, otherwise still dwells 3 s.
            _ = app.wait(for: .runningBackgroundSuspended, timeout: 3)
            captureAppSwitcher("Switcher before return \(trip)")
            resume(app)
            assertChatVisible(app, "After return \(trip)")
            assertPixelsVisible(app, "After return \(trip)")
        }
    }

    /// The acceptance run: more than five minutes in the background, with and without a scene
    /// discard. Slow, so it only runs when `HC_LONG_BACKGROUND_SECONDS` is set (pass
    /// `TEST_RUNNER_HC_LONG_BACKGROUND_SECONDS=310` to xcodebuild).
    @MainActor
    func testLongBackgroundComesBackWithContent() throws {
        let dwell = try longDwell()
        let app = launch(Self.baseArgs)
        assertChatVisible(app, "Before the long background stay")
        background(app)
        Thread.sleep(forTimeInterval: dwell)
        captureAppSwitcher("Switcher after \(Int(dwell)) s in the background")
        resume(app)
        assertChatVisible(app, "After \(Int(dwell)) s in the background")
        assertPixelsVisible(app, "After \(Int(dwell)) s in the background")
    }

    @MainActor
    func testLongBackgroundThenDiscardComesBackWithContent() throws {
        let dwell = try longDwell()
        let app = launch(Self.baseArgs + [Self.discardArg])
        assertChatVisible(app, "Before the long background stay")
        background(app)
        Thread.sleep(forTimeInterval: dwell)
        resume(app)
        assertContentVisible(app, "After \(Int(dwell)) s in the background and a scene discard")
        assertPixelsVisible(app, "After \(Int(dwell)) s in the background and a scene discard")
        XCTAssertTrue(waitUntil { sceneCount(app) == 2 }, "The app must come back in a new scene")
    }

    /// The iPhone path for a reclaimed scene: the process dies in the background and the next
    /// tap launches it cold. The switcher must keep a non-blank card while the app is gone, and
    /// the cold launch must come back with content.
    @MainActor
    func testColdRelaunchAfterBackgroundKillComesBackWithContent() throws {
        let app = launch(Self.baseArgs)
        assertChatVisible(app, "Before backgrounding")
        for trip in 1...2 {
            background(app)
            // Replaces a fixed 2 s dwell: returns once iOS suspends the app, otherwise still dwells 3 s.
            _ = app.wait(for: .runningBackgroundSuspended, timeout: 3)
            app.terminate()
            captureAppSwitcher("Switcher after the process was killed \(trip)")
            app.launch()
            attachScreenshot("Right after the cold launch \(trip)")
            assertContentVisible(app, "After the cold launch \(trip)")
            assertPixelsVisible(app, "After the cold launch \(trip)")
        }
    }

    // MARK: - Helpers

    /// On screen: the element has a frame inside the window. Unlike `isHittable`, this never
    /// raises when an element is mid-transition without a valid activation point.
    @MainActor
    private func onScreen(_ element: XCUIElement, in app: XCUIApplication) -> Bool {
        guard element.exists else { return false }
        let frame = element.frame
        return !frame.isEmpty && mainWindow(app).frame.intersects(frame)
    }

    private func longDwell() throws -> TimeInterval {
        let raw = ProcessInfo.processInfo.environment["HC_LONG_BACKGROUND_SECONDS"] ?? ""
        let seconds = TimeInterval(raw) ?? 0
        try XCTSkipUnless(seconds > 0, "Set HC_LONG_BACKGROUND_SECONDS to run the long background test")
        return seconds
    }

    @MainActor
    private func sceneCount(_ app: XCUIApplication) -> Int {
        // While the old view tree is torn down both may carry a probe; the newest counts.
        let probes = app.descendants(matching: .any).matching(identifier: "scene-count")
        XCTAssertTrue(probes.firstMatch.waitForExistence(timeout: 10), "DEBUG scene-count probe must exist")
        return probes.allElementsBoundByIndex.compactMap { Int($0.value as? String ?? "") }.max() ?? -1
    }

    /// The app's window.
    @MainActor
    private func mainWindow(_ app: XCUIApplication) -> XCUIElement {
        app.windows.element(boundBy: 0)
    }

    @MainActor
    private func launch(_ args: [String]) -> XCUIApplication {
        let app = XCUIApplication.happyClaw()
        app.launchArguments = args
        app.launch()
        XCTAssertTrue(app.chatChromeAnchor.waitForExistence(timeout: 30), "Demo chat must render")
        return app
    }

    @MainActor
    private func background(_ app: XCUIApplication) {
        XCTAssertTrue(UITestWaits.sendToBackground(app), "App must reach the background (state rawValue=\(app.state.rawValue))")
    }

    @MainActor
    private func resume(_ app: XCUIApplication) {
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30), "App must return to the foreground")
        attachScreenshot("Right after returning")
    }

    /// Opens the app switcher, attaches what it shows, and leaves it. Usually starts from the home
    /// screen; if `UITestWaits.sendToBackground` had to fall back to Settings (#209), it starts from
    /// Settings and the screenshot also shows a Settings card (see that trip's fallback activity).
    @MainActor
    private func captureAppSwitcher(_ name: String) {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let window = springboard.windows.firstMatch
        guard window.waitForExistence(timeout: 5) else { return }
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.998))
            .press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55)),
                   withVelocity: .slow, thenHoldForDuration: 1.2)
        Thread.sleep(forTimeInterval: 1)
        attachScreenshot(name)
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: 1)
    }

    private func attachScreenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func assertChatVisible(_ app: XCUIApplication, _ moment: String) {
        let scroll = mainWindow(app).chatMessageList
        XCTAssertTrue(scroll.waitForExistence(timeout: 15), "\(moment): message list must exist")
        XCTAssertTrue(waitUntil { scroll.staticTexts.allElementsBoundByIndex.contains { onScreen($0, in: app) } },
                      "\(moment): at least one message must be on screen")
    }

    /// A rebuilt scene may open on the chat or on the session list; either way something is on
    /// screen.
    @MainActor
    private func assertContentVisible(_ app: XCUIApplication, _ moment: String) {
        let scroll = mainWindow(app).chatMessageList
        let rows = mainWindow(app).buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "feed-session-"))
        let visible = waitUntil(timeout: 15) {
            scroll.staticTexts.allElementsBoundByIndex.contains { onScreen($0, in: app) }
                || rows.allElementsBoundByIndex.contains { onScreen($0, in: app) }
                || onScreen(mainWindow(app).tabBars.firstMatch, in: app)
                // Regular-width iPad has no tab bar; its bottom account/menu controls play that role (#300, FLP-477).
                || onScreen(mainWindow(app).buttons["section-bar-platform"], in: app)
                || onScreen(mainWindow(app).buttons["sidebar-workspace-menu"], in: app)
        }
        if !visible { attachScreenshot("\(moment): blank") }
        XCTAssertTrue(visible, "\(moment): a message, a session row or the tab bar / section bar must be on screen")
    }

    /// The accessibility tree can list a laid-out message while nothing is drawn, so the checks
    /// above cannot see a blank canvas. This one looks at the pixels of the key window and
    /// attaches the frame it decided on, with how long the content took to appear.
    @MainActor
    private func assertPixelsVisible(_ app: XCUIApplication, _ moment: String, timeout: TimeInterval = 15) {
        let start = Date()
        var shot = mainWindow(app).screenshot()
        let drawn = waitUntil(timeout: timeout) {
            shot = mainWindow(app).screenshot()
            return !Self.isBlank(shot.image)
        }
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = drawn
            ? "\(moment): drawn after \(String(format: "%.1f", Date().timeIntervalSince(start))) s"
            : "\(moment): blank for \(Int(timeout)) s"
        attachment.lifetime = .keepAlways
        add(attachment)
        if !drawn {
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = "\(moment): accessibility tree"
            tree.lifetime = .keepAlways
            add(tree)
        }
        XCTAssertTrue(drawn, "\(moment): the window must draw content, not a blank canvas")
    }

    /// Blank: below the status bar, fewer than `minimumDrawnShare` of the pixels of a downscaled copy differ
    /// visibly from the most common colour. Text, bubbles and code blocks clear that easily.
    static func isBlank(_ image: UIImage) -> Bool {
        guard let cg = image.cgImage else { return true }
        let width = 48, height = 96
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return true }
        // Memory row 0 is the top of the image; skip the status bar and the bottom edge.
        let rows = (height * 12 / 100)..<(height * 96 / 100)
        var luma: [Int] = []
        for y in rows {
            for x in 0..<width {
                let i = (y * width + x) * 4
                luma.append((Int(pixels[i]) * 299 + Int(pixels[i + 1]) * 587 + Int(pixels[i + 2]) * 114) / 1000)
            }
        }
        var counts = [Int: Int]()
        for value in luma { counts[value / 8, default: 0] += 1 }
        let background = (counts.max { $0.value < $1.value }?.key ?? 0) * 8 + 4
        let differing = luma.filter { abs($0 - background) > 24 }.count
        return Double(differing) < Double(luma.count) * minimumDrawnShare(image)
    }

    /// The share of differing pixels below which a screenshot counts as blank: 1 % of a phone screen
    /// (402 x 874 pt). The same few lines of text cover a smaller share of an iPad, so the bar shrinks
    /// with the window's area: on an 11-inch iPad a two-message chat measures 0.63 %, the same chat
    /// without its messages 0.26 %, and the bar is 0.35 %.
    static func minimumDrawnShare(_ image: UIImage) -> Double {
        XCTAssertGreaterThan(image.scale, 1, "Screenshots must be measured in points")
        return 0.01 * min(1, 402 * 874 / max(image.size.width * image.size.height, 1))
    }

    private func waitUntil(timeout: TimeInterval = 8, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.5)
        } while Date() < deadline
        return false
    }
}
