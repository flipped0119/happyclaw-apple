import XCTest
import UIKit

/// Real-network, non-demo end-to-end UI tests driving the live iOS app against an in-process
/// loopback HTTP/1.1 + RFC 6455 WebSocket server (`127.0.0.1:<port>`).
///
/// Covers interactive journeys that `--demo` skips:
/// 1. Clean launch into `ServerLoginView` (`--reset-auth`).
/// 2. Live ATS refusal UI on plaintext public `http://example.com:3000` (inline warning + disabled probe/submit).
/// 3. Live `GET /api/auth/status` server connectivity probe (`已连通 · 标准版`).
/// 4. Real password login (`POST /api/auth/login`), workspace/session bootstrap, and WebSocket connection.
/// 5. Typing a message in the real composer, tapping Send, and receiving a streamed WebSocket reply.
/// 6. Backgrounding and returning to foreground while an away message arrives, verifying rendered pixels
///    and live resync delivery.
///
/// Every milestone attaches a `.keepAlways` screenshot to the `.xcresult` bundle so CI exports visual
/// proof alongside failure diagnostics.
final class HappyClawLoopbackE2EUITests: XCTestCase {
    private static let messageScrollID = "chat-message-scroll"

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    override func tearDownWithError() throws {
        if let run = testRun, run.totalFailureCount > 0 {
            let (pngData, treeText) = MainActor.assumeIsolated {
                (XCUIScreen.main.screenshot().pngRepresentation, XCUIApplication().debugDescription)
            }
            let screenshot = XCTAttachment(data: pngData, uniformTypeIdentifier: "public.png")
            screenshot.name = "99-failure-screen"
            screenshot.lifetime = .keepAlways
            add(screenshot)

            let tree = XCTAttachment(string: treeText)
            tree.name = "99-failure-accessibility-tree"
            tree.lifetime = .keepAlways
            add(tree)
        }
    }

    @MainActor
    func testRealLoginATSGuardProbeAndLiveStreamingChatE2E() throws {
        let server = try LoopbackHappyClawUITestServer()
        try server.start()
        addTeardownBlock {
            server.stop()
        }

        let app = XCUIApplication()
        app.launchArguments = ["--reset-auth"]
        app.launch()

        // 1. Clean signed-out launch renders ServerLoginView.
        let urlField = app.textFields["login-server-url"]
        XCTAssertTrue(urlField.waitForExistence(timeout: 20), "Clean launch with --reset-auth must show ServerLoginView")
        attachScreenshot("01-login-screen")

        // 2. ATS refusal UI on plaintext public HTTP URL (RFC-0001 #115 / R0-5.6).
        replaceText(in: urlField, with: "http://example.com:3000", in: app)
        let atsWarning = app.descendants(matching: .any)["login-ats-blocked"]
        XCTAssertTrue(atsWarning.waitForExistence(timeout: 5), "Plaintext public HTTP URL must show inline ATS refusal banner")

        let probeButton = app.buttons["login-probe-button"]
        let submitButton = app.buttons["login-submit-button"]
        scrollToElement(probeButton, in: app)
        XCTAssertTrue(probeButton.waitForExistence(timeout: 5), "Server probe button must exist")
        XCTAssertFalse(probeButton.isEnabled, "Server probe button must stay disabled for ATS-blocked URL")
        scrollToElement(submitButton, in: app)
        XCTAssertTrue(submitButton.waitForExistence(timeout: 5), "Login submit button must exist")
        XCTAssertFalse(submitButton.isEnabled, "Login submit button must stay disabled for ATS-blocked URL")
        attachScreenshot("02-ats-refusal")

        // 3. Replace with local loopback server URL and probe connectivity.
        scrollToElement(urlField, in: app, swipeDown: true)
        replaceText(in: urlField, with: server.baseURLString, in: app)
        XCTAssertTrue(waitUntil(timeout: 5) { !atsWarning.exists }, "Loopback HTTP URL must clear inline ATS refusal banner")

        let usernameField = app.textFields["login-username"]
        XCTAssertTrue(usernameField.waitForExistence(timeout: 5), "Username field must exist")
        replaceText(in: usernameField, with: LoopbackHappyClawUITestServer.expectedUsername, in: app)

        let passwordField = app.secureTextFields["login-password"]
        XCTAssertTrue(passwordField.waitForExistence(timeout: 5), "Password field must exist")
        replaceText(in: passwordField, with: LoopbackHappyClawUITestServer.expectedPassword, in: app)

        scrollToElement(probeButton, in: app)
        XCTAssertTrue(waitUntil(timeout: 5) { probeButton.isEnabled && probeButton.isHittable }, "Probe button must be enabled for loopback URL")
        probeButton.tap()

        let probeStatus = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == %@ AND label CONTAINS %@", "login-probe-status", "已连通")
        ).firstMatch
        XCTAssertTrue(probeStatus.waitForExistence(timeout: 10), "Server probe must report reachable status ('已连通')")
        XCTAssertGreaterThanOrEqual(server.probeRequestCount, 1, "Loopback server must receive real /api/auth/status probe")
        attachScreenshot("03-server-probed")

        // 4. Submit real password login and verify connected chat renders historical messages.
        scrollToElement(submitButton, in: app)
        XCTAssertTrue(waitUntil(timeout: 5) { submitButton.isEnabled && submitButton.isHittable }, "Login submit button must be enabled")
        submitButton.tap()

        let filesToolbarButton = app.buttons["工作区文件与 Git 变更"]
        XCTAssertTrue(filesToolbarButton.waitForExistence(timeout: 20), "Real login must bootstrap into ChatFeatureView")
        XCTAssertGreaterThanOrEqual(server.loginRequestCount, 1, "Loopback server must receive real /api/auth/login request")
        XCTAssertTrue(
            waitUntil(timeout: 10) { server.wsConnectionCount >= 1 },
            "Real login must establish live WebSocket connection to loopback server"
        )

        let messageScroll = app.scrollViews[Self.messageScrollID]
        XCTAssertTrue(messageScroll.waitForExistence(timeout: 10), "Chat message scroll view must render")
        XCTAssertTrue(
            messageScroll.staticTexts[LoopbackHappyClawUITestServer.initialAssistantMessage].waitForExistence(timeout: 10),
            "Historical assistant message from loopback server must appear"
        )
        // iOS AutoFill Password Manager may present a system "Save Password?" alert right after password login.
        dismissSystemSavePasswordPromptIfPresent(in: app)
        assertWindowNotBlank(app, moment: "04-connected-chat", allowKnownIPadResumeBlank: false)

        // 5. Type a real message in the composer, tap Send, and verify live WS streaming + final persisted reply.
        let composer = findComposerInput(in: app)
        XCTAssertTrue(composer.waitForExistence(timeout: 10), "Chat composer text input must exist")
        focusTextInput(composer, in: app, scrollable: false)
        let outgoingPrompt = "Verify loopback E2E streaming"
        composer.typeText(outgoingPrompt)

        let sendButton = app.buttons["发送消息"]
        XCTAssertTrue(sendButton.waitForExistence(timeout: 5), "Send button must exist")
        XCTAssertTrue(waitUntil(timeout: 5) { sendButton.isEnabled && sendButton.isHittable }, "Send button must enable after typing")
        sendButton.tap()

        XCTAssertTrue(
            waitUntil(timeout: 10) { server.sentMessageContents.contains(outgoingPrompt) },
            "Loopback server must receive POST /api/messages with the typed prompt"
        )
        XCTAssertTrue(
            messageScroll.staticTexts[outgoingPrompt].waitForExistence(timeout: 10),
            "Sent user prompt must render in chat transcript"
        )
        XCTAssertTrue(
            messageScroll.staticTexts[LoopbackHappyClawUITestServer.fullStreamedReply].waitForExistence(timeout: 15),
            "Live WebSocket streamed assistant reply must render in chat transcript"
        )
        attachScreenshot("05-streamed-reply")

        // 6. Background the app, deliver an away reply on the loopback server, and return to foreground.
        let awayReply = "后台期间到达的真实推送消息 E2E-AWAY"
        XCUIDevice.shared.press(.home)
        let backgrounded = NSPredicate(
            format: "state == %@ OR state == %@",
            NSNumber(value: XCUIApplication.State.runningBackground.rawValue),
            NSNumber(value: XCUIApplication.State.runningBackgroundSuspended.rawValue)
        )
        let bgWait = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: backgrounded, object: app)], timeout: 30)
        XCTAssertEqual(bgWait, .completed, "App must reach background state")

        server.appendAwayAssistantMessage(awayReply)
        Thread.sleep(forTimeInterval: 1.0)

        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30), "App must return to foreground")
        XCTAssertTrue(
            messageScroll.staticTexts[awayReply].waitForExistence(timeout: 15),
            "Away assistant message must appear after foreground resync"
        )
        assertWindowNotBlank(app, moment: "06-resumed-after-background", allowKnownIPadResumeBlank: true)
    }

    // MARK: - Helpers

    @MainActor
    private func findComposerInput(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(
            NSPredicate(
                format: "(elementType == %d OR elementType == %d) AND (label CONTAINS %@ OR placeholderValue CONTAINS %@)",
                XCUIElement.ElementType.textView.rawValue,
                XCUIElement.ElementType.textField.rawValue,
                "发消息",
                "发消息"
            )
        ).firstMatch
    }

    @MainActor
    private func hasKeyboardFocus(_ element: XCUIElement) -> Bool {
        if element.responds(to: Selector(("hasKeyboardFocus"))),
           (element.value(forKey: "hasKeyboardFocus") as? Bool) == true {
            return true
        }
        return element.descendants(matching: .any)
            .matching(NSPredicate(format: "hasKeyboardFocus == true"))
            .firstMatch.exists
    }

    @MainActor
    private func isObstructedByKeyboard(_ element: XCUIElement, in app: XCUIApplication) -> Bool {
        guard app.keyboards.count > 0 else { return false }
        let keyboardFrame = app.keyboards.firstMatch.frame
        guard keyboardFrame.height > 10 else { return false }
        return element.frame.maxY > keyboardFrame.minY - 12
    }

    @MainActor
    private func dragFormInSafeRegion(in app: XCUIApplication, scrollContentDown: Bool) {
        let window = app.windows.firstMatch
        let windowHeight = max(window.frame.height, 1)
        let safeBottomRatio: CGFloat
        if app.keyboards.count > 0, app.keyboards.firstMatch.frame.height > 10 {
            let kbRatio = app.keyboards.firstMatch.frame.minY / windowHeight
            safeBottomRatio = min(0.42, max(0.24, kbRatio - 0.06))
        } else {
            safeBottomRatio = 0.65
        }
        let topRatio: CGFloat = 0.16
        let start = window.coordinate(
            withNormalizedOffset: CGVector(dx: 0.5, dy: scrollContentDown ? topRatio : safeBottomRatio)
        )
        let end = window.coordinate(
            withNormalizedOffset: CGVector(dx: 0.5, dy: scrollContentDown ? safeBottomRatio : topRatio)
        )
        start.press(forDuration: 0.02, thenDragTo: end)
    }

    @MainActor
    private func dismissSystemSavePasswordPromptIfPresent(in app: XCUIApplication) {
        let notNowPredicate = NSPredicate(
            format: "label IN %@",
            ["Not Now", "以后", "暂不", "Never for This Website"]
        )
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for host in [springboard, app] {
            let candidate = host.buttons.matching(notNowPredicate).firstMatch
            if candidate.exists && candidate.isHittable {
                candidate.tap()
                _ = waitUntil(timeout: 2.0) { !candidate.exists }
                return
            }
        }
    }

    @MainActor
    private func focusTextInput(_ element: XCUIElement, in app: XCUIApplication, scrollable: Bool = true) {
        XCTAssertTrue(element.waitForExistence(timeout: 5), "Text input must exist before focusing")
        for attempt in 0..<6 {
            if hasKeyboardFocus(element) {
                return
            }
            if !element.isHittable || attempt > 0 {
                dismissSystemSavePasswordPromptIfPresent(in: app)
            }
            if scrollable && (!element.isHittable || isObstructedByKeyboard(element, in: app)) {
                let aboveViewport = element.frame.minY < 60
                dragFormInSafeRegion(in: app, scrollContentDown: aboveViewport)
            }
            if element.isHittable && !isObstructedByKeyboard(element, in: app) {
                if attempt >= 2 {
                    // Tap the upper editable text line in case a bottom scroll indicator subview overlaps center.
                    element.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.30)).tap()
                } else {
                    element.tap()
                }
                if waitUntil(timeout: 1.5, { hasKeyboardFocus(element) }) {
                    return
                }
            } else if !scrollable {
                // Dismiss any remote system dimming overlay (e.g. AutoFill Save Password sheet) by tapping
                // the element's screen coordinate, then retry focusing on the next iteration.
                element.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.30)).tap()
                if waitUntil(timeout: 1.0, { hasKeyboardFocus(element) }) {
                    return
                }
                Thread.sleep(forTimeInterval: 0.4)
            }
        }
        dismissSystemSavePasswordPromptIfPresent(in: app)
        element.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.30)).tap()
        XCTAssertTrue(
            waitUntil(timeout: 3.0) { hasKeyboardFocus(element) },
            "Text input must acquire keyboard focus before typing"
        )
    }

    @MainActor
    private func replaceText(in element: XCUIElement, with text: String, in app: XCUIApplication) {
        focusTextInput(element, in: app)
        for _ in 0..<2 {
            guard let current = element.value as? String,
                  !current.isEmpty,
                  current != element.placeholderValue else {
                break
            }
            if element.isHittable && !isObstructedByKeyboard(element, in: app) {
                element.coordinate(withNormalizedOffset: CGVector(dx: 0.96, dy: 0.5)).tap()
            }
            let deleteSequence = String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count + 4)
            element.typeText(deleteSequence)
        }
        element.typeText(text)
    }

    @MainActor
    private func scrollToElement(_ element: XCUIElement, in app: XCUIApplication, swipeDown: Bool = false) {
        for _ in 0..<5 {
            if element.exists && element.isHittable && !isObstructedByKeyboard(element, in: app) {
                return
            }
            dragFormInSafeRegion(in: app, scrollContentDown: swipeDown)
        }
    }

    @MainActor
    private func attachScreenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func assertWindowNotBlank(_ app: XCUIApplication, moment: String, allowKnownIPadResumeBlank: Bool) {
        var shot = app.windows.firstMatch.screenshot()
        let drawn = waitUntil(timeout: 12) {
            shot = app.windows.firstMatch.screenshot()
            return !HappyClawSceneRebuildUITests.isBlank(shot.image)
        }
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = drawn ? moment : "\(moment)-BLANK"
        attachment.lifetime = .keepAlways
        add(attachment)

        if allowKnownIPadResumeBlank && UIDevice.current.userInterfaceIdiom == .pad {
            let options = XCTExpectedFailure.Options()
            options.isStrict = false
            XCTExpectFailure("iPad 回前台整窗空白已知问题（与 HappyClawSceneRebuildUITests 一致）", options: options) {
                XCTAssertTrue(drawn, "\(moment): rendered window must not be a blank canvas")
            }
            return
        }
        XCTAssertTrue(drawn, "\(moment): rendered window must not be a blank canvas")
    }

    private func waitUntil(timeout: TimeInterval = 8, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.25)
        } while Date() < deadline
        return false
    }
}
