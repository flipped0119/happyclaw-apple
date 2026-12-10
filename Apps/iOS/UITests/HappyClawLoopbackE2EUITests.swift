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
    private var activeServer: LoopbackHappyClawUITestServer?

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    override func tearDownWithError() throws {
        let serverSummary = activeServer?.requestLogSummary
        activeServer = nil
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

            if let serverSummary {
                let reqLog = XCTAttachment(string: serverSummary)
                reqLog.name = "99-failure-loopback-requests"
                reqLog.lifetime = .keepAlways
                add(reqLog)
            }
        }
    }

    @MainActor
    func testRealLoginATSGuardProbeAndLiveStreamingChatE2E() throws {
        let server = try LoopbackHappyClawUITestServer()
        try server.start()
        activeServer = server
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

        let probeStatus = app.descendants(matching: .any)["login-probe-reachable"].firstMatch
        XCTAssertTrue(probeStatus.waitForExistence(timeout: 10), "Server probe must report reachable status")
        XCTAssertGreaterThanOrEqual(server.probeRequestCount, 1, "Loopback server must receive real /api/auth/status probe")
        attachScreenshot("03-server-probed")

        // 4. Submit real password login and verify connected chat renders historical messages.
        scrollToElement(submitButton, in: app)
        XCTAssertTrue(waitUntil(timeout: 5) { submitButton.isEnabled && submitButton.isHittable }, "Login submit button must be enabled")
        submitButton.tap()

        let filesToolbarButton = app.buttons["chat-files-button"]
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
        assertWindowNotBlank(app, moment: "04-connected-chat")

        // 5. Type a real message in the composer, tap Send, and verify live WS streaming + final persisted reply.
        let composer = findComposerInput(in: app)
        XCTAssertTrue(composer.waitForExistence(timeout: 10), "Chat composer text input must exist")
        focusTextInput(composer, in: app, scrollable: false)
        let outgoingPrompt = "Verify loopback E2E streaming"
        composer.typeText(outgoingPrompt)

        let sendButton = app.buttons["chat-send-button"]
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
        assertWindowNotBlank(app, moment: "05-streamed-reply")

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

        // Synchronously persists the away message and flushes active WS frames before resuming.
        server.appendAwayAssistantMessage(awayReply)

        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30), "App must return to foreground")
        XCTAssertTrue(
            messageScroll.staticTexts[awayReply].waitForExistence(timeout: 15),
            "Away assistant message must appear after foreground resync"
        )
        assertWindowNotBlank(app, moment: "06-resumed-after-background")

        // 7. Attach the complete HTTP/WS request trace. Hard-fail on invalid group/workspace JIDs,
        // mismatched sessions, or unmapped mutating requests; surface unmapped read-only GETs as a
        // non-blocking soft signal so unrelated feature PRs adding bootstrap endpoints never break Release tests.
        let requestLog = XCTAttachment(string: server.requestLogSummary)
        requestLog.name = "07-loopback-request-log"
        requestLog.lifetime = .keepAlways
        add(requestLog)
        XCTAssertEqual(
            server.invalidRouteRequests,
            [],
            "Loopback server received invalid group/workspace route or unmapped mutating request(s): \(server.invalidRouteRequests)"
        )
        let unmappedReads = server.unmappedReadRequests
        if !unmappedReads.isEmpty {
            XCTContext.runActivity(named: "Unmapped read-only GET routes (\(unmappedReads.count))") { activity in
                let note = XCTAttachment(string: unmappedReads.joined(separator: "\n"))
                note.name = "07-unmapped-read-routes"
                note.lifetime = .keepAlways
                activity.add(note)
                let options = XCTExpectedFailure.Options()
                options.isStrict = false
                XCTExpectFailure("新增只读 GET 端点尚未登记到 LoopbackHappyClawUITestRoutes（不阻断发版，请在后续补齐夹具）", options: options) {
                    XCTAssertEqual(unmappedReads, [], "Unmapped read-only GET routes: \(unmappedReads)")
                }
            }
        }
    }

    @MainActor
    func testDarkModeSignedInExitAndReentryKeepsChatRendered() throws {
        let previousAppearance = XCUIDevice.shared.appearance
        addTeardownBlock {
            MainActor.assumeIsolated {
                XCUIDevice.shared.appearance = previousAppearance
            }
        }

        let server = try LoopbackHappyClawUITestServer()
        try server.start()
        activeServer = server
        addTeardownBlock {
            server.stop()
        }

        let app = XCUIApplication()
        app.launchArguments = [
            "--reset-auth",
            "--ui-appearance-dark",
            "--debug-rebuild-scene-after-background",
        ]
        app.launch()
        XCUIDevice.shared.appearance = .dark

        // 1. Real password login in Dark Mode.
        let urlField = app.textFields["login-server-url"]
        XCTAssertTrue(urlField.waitForExistence(timeout: 20), "Clean Dark Mode launch must show ServerLoginView")
        replaceText(in: urlField, with: server.baseURLString, in: app)

        let usernameField = app.textFields["login-username"]
        XCTAssertTrue(usernameField.waitForExistence(timeout: 5), "Username field must exist")
        replaceText(in: usernameField, with: LoopbackHappyClawUITestServer.expectedUsername, in: app)

        let passwordField = app.secureTextFields["login-password"]
        XCTAssertTrue(passwordField.waitForExistence(timeout: 5), "Password field must exist")
        replaceText(in: passwordField, with: LoopbackHappyClawUITestServer.expectedPassword, in: app)

        let submitButton = app.buttons["login-submit-button"]
        scrollToElement(submitButton, in: app)
        XCTAssertTrue(waitUntil(timeout: 5) { submitButton.isEnabled && submitButton.isHittable }, "Login submit button must enable")
        submitButton.tap()

        let messageScroll = app.scrollViews[Self.messageScrollID]
        XCTAssertTrue(messageScroll.waitForExistence(timeout: 20), "Dark Mode login must bootstrap into ChatFeatureView")
        XCTAssertTrue(
            messageScroll.staticTexts[LoopbackHappyClawUITestServer.initialAssistantMessage].waitForExistence(timeout: 10),
            "Initial primary assistant message must render after login"
        )
        dismissSystemSavePasswordPromptIfPresent(in: app)
        assertWindowNotBlank(app, moment: "dark-01-connected-primary", expectDarkAppearance: true)

        // 2. Switch to the secondary workspace/session ("第二工作区对话") so window-scoped UserDefaults diverges
        //    from the initial bootstrap store selection (`e2e-1`).
        switchToSession(
            workspaceJid: LoopbackHappyClawUITestServer.secondaryWorkspaceJid,
            sessionId: LoopbackHappyClawUITestServer.secondarySessionId,
            in: app
        )
        XCTAssertTrue(
            messageScroll.staticTexts[LoopbackHappyClawUITestServer.secondaryInitialAssistantMessage].waitForExistence(timeout: 10),
            "Secondary workspace conversation history must render after switching sessions"
        )
        assertWindowNotBlank(app, moment: "dark-02-switched-secondary", expectDarkAppearance: true)

        // 3. Focus the composer so the software keyboard is open (exact #139 trigger in Dark Mode),
        //    background the app, discard & rebuild the scene (`--debug-rebuild-scene-after-background`),
        //    and deliver an away message WITHOUT WS push so only foreground HTTP resync can fetch it.
        let composer = findComposerInput(in: app)
        XCTAssertTrue(composer.waitForExistence(timeout: 10), "Composer input must exist in secondary session")
        focusTextInput(composer, in: app, scrollable: false)
        XCTAssertTrue(
            waitUntil(timeout: 5) { isKeyboardVisible(in: app) },
            "Software keyboard must be open in Dark Mode before backgrounding (#139)"
        )

        let awayAfterSceneDiscard = "暗色后台场景重建消息 E2E-DARK-REBUILD"
        XCUIDevice.shared.press(.home)
        let backgrounded = NSPredicate(
            format: "state == %@ OR state == %@",
            NSNumber(value: XCUIApplication.State.runningBackground.rawValue),
            NSNumber(value: XCUIApplication.State.runningBackgroundSuspended.rawValue)
        )
        let bgWait = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: backgrounded, object: app)], timeout: 30)
        XCTAssertEqual(bgWait, .completed, "App must reach background state in Dark Mode")

        server.appendAwayAssistantMessage(awayAfterSceneDiscard, isPrimary: false, broadcastOverWS: false)

        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30), "App must return to foreground after scene discard")
        XCTAssertTrue(
            waitUntil(timeout: 10) { self.sceneCount(in: app) == 2 },
            "Returning from background must mount a rebuilt SceneSession (scene-count=\(sceneCount(in: app)))"
        )
        XCTAssertTrue(
            messageScroll.staticTexts[awayAfterSceneDiscard].waitForExistence(timeout: 15),
            "Rebuilt scene must restore secondary session before foreground resync and render away message"
        )
        assertWindowNotBlank(app, moment: "dark-03-resumed-rebuilt-scene", expectDarkAppearance: true)

        // 4. Force-quit and cold-relaunch signed-in (`app.terminate()` -> `app.launch()` without `--reset-auth`)
        //    to verify Keychain + SWR disk cache + live bootstrap opens directly in the secondary session
        //    with zero Dark Mode black screen.
        app.terminate()
        let awayAfterColdRelaunch = "暗色强退冷启动消息 E2E-DARK-RELAUNCH"
        server.appendAwayAssistantMessage(awayAfterColdRelaunch, isPrimary: false, broadcastOverWS: false)

        app.launchArguments = ["--ui-appearance-dark"]
        app.launch()
        XCUIDevice.shared.appearance = .dark

        let relaunchedScroll = app.scrollViews[Self.messageScrollID]
        XCTAssertTrue(relaunchedScroll.waitForExistence(timeout: 20), "Signed-in cold relaunch must open ChatFeatureView directly")
        XCTAssertTrue(
            relaunchedScroll.staticTexts[LoopbackHappyClawUITestServer.secondaryInitialAssistantMessage].waitForExistence(timeout: 15),
            "Signed-in cold relaunch must restore secondary session history"
        )
        XCTAssertTrue(
            relaunchedScroll.staticTexts[awayAfterColdRelaunch].waitForExistence(timeout: 15),
            "Signed-in cold relaunch live bootstrap must render away reply in secondary session"
        )
        assertWindowNotBlank(app, moment: "dark-04-cold-relaunch-signed-in", expectDarkAppearance: true)

        XCTAssertEqual(
            server.invalidRouteRequests,
            [],
            "Dark Mode exit & re-entry E2E received invalid route request(s): \(server.invalidRouteRequests)"
        )
    }

    // MARK: - Helpers

    @MainActor
    private func sceneCount(in app: XCUIApplication) -> Int {
        let probes = app.descendants(matching: .any).matching(identifier: "scene-count")
        guard probes.firstMatch.waitForExistence(timeout: 10) else { return -1 }
        return probes.allElementsBoundByIndex.compactMap { Int($0.value as? String ?? "") }.max() ?? -1
    }

    @MainActor
    private func switchToSession(workspaceJid: String, sessionId: String, in app: XCUIApplication) {
        dismissSystemSavePasswordPromptIfPresent(in: app)
        let rowId = "feed-session-\(workspaceJid)::\(sessionId)"
        let row = app.buttons[rowId].firstMatch
        for _ in 0..<3 where !(row.exists && row.isHittable) {
            dismissSystemSavePasswordPromptIfPresent(in: app)
            let navLeading = app.navigationBars.buttons.element(boundBy: 0)
            if navLeading.waitForExistence(timeout: 5) {
                navLeading.tap()
            }
            _ = waitUntil(timeout: 3) { row.exists && row.isHittable }
        }
        XCTAssertTrue(row.waitForExistence(timeout: 10), "Session row \(rowId) must exist in conversation feed")
        XCTAssertTrue(waitUntil(timeout: 10) { row.isHittable }, "Session row \(rowId) must become hittable")
        row.tap()

        // On iPad portrait, tapping a row inside an overlay sidebar leaves the overlay above detail until dismissed.
        if UIDevice.current.userInterfaceIdiom == .pad {
            let scroll = app.scrollViews[Self.messageScrollID].firstMatch
            if waitUntil(timeout: 1.5, {
                row.exists && row.isHittable && scroll.exists && row.frame.maxX > scroll.frame.minX + 40
            }) {
                dismissOverlaySidebarIfNeeded(in: app, scroll: scroll)
                _ = waitUntil(timeout: 3.0) { !row.exists || !row.isHittable }
            }
        }
    }

    @MainActor
    private func dismissOverlaySidebarIfNeeded(in app: XCUIApplication, scroll: XCUIElement) {
        let popoverDismissButton = app.buttons["PopoverDismissRegion"].firstMatch
        if popoverDismissButton.exists && popoverDismissButton.isHittable {
            popoverDismissButton.tap()
            return
        }
        let popoverDismissRegion = app.otherElements["PopoverDismissRegion"].firstMatch
        if popoverDismissRegion.exists && popoverDismissRegion.isHittable {
            popoverDismissRegion.tap()
            return
        }
        let hideSidebar = app.buttons.matching(
            NSPredicate(format: "label IN %@", ["Hide Sidebar", "隐藏边栏", "隐藏侧边栏", "Toggle Sidebar", "切换边栏", "切换侧边栏"])
        ).firstMatch
        if hideSidebar.exists && hideSidebar.isHittable {
            hideSidebar.tap()
            return
        }
        if scroll.exists && scroll.isHittable {
            scroll.tap()
        }
    }

    @MainActor
    private func findComposerInput(in app: XCUIApplication) -> XCUIElement {
        let textField = app.textFields["chat-composer-input"].firstMatch
        if textField.exists {
            return textField
        }
        let textView = app.textViews["chat-composer-input"].firstMatch
        return textView.exists ? textView : textField
    }

    @MainActor
    private func isKeyboardVisible(in app: XCUIApplication) -> Bool {
        let keyboard = app.keyboards.firstMatch
        return keyboard.exists && keyboard.frame.height > 10
    }

    @MainActor
    private func isObstructedByKeyboard(_ element: XCUIElement, in app: XCUIApplication) -> Bool {
        guard isKeyboardVisible(in: app) else { return false }
        let keyboardFrame = app.keyboards.firstMatch.frame
        return element.frame.maxY > keyboardFrame.minY - 12
    }

    @MainActor
    private func dragFormInSafeRegion(in app: XCUIApplication, scrollContentDown: Bool) {
        let window = app.windows.firstMatch
        let windowHeight = max(window.frame.height, 1)
        let safeBottomRatio: CGFloat
        if isKeyboardVisible(in: app) {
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
        let dismissLabels = ["Not Now", "以后", "暂不", "Never for This Website", "从不"]
        if app.alerts.firstMatch.exists || app.sheets.firstMatch.exists || app.windows.count > 1 {
            for label in dismissLabels {
                let candidate = app.buttons[label].firstMatch
                if candidate.exists && candidate.isHittable {
                    candidate.tap()
                    _ = waitUntil(timeout: 2.0) { !candidate.exists }
                    return
                }
            }
        }
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        if springboard.alerts.firstMatch.exists || springboard.sheets.firstMatch.exists {
            for label in dismissLabels {
                let candidate = springboard.buttons[label].firstMatch
                if candidate.exists && candidate.isHittable {
                    candidate.tap()
                    _ = waitUntil(timeout: 2.0) { !candidate.exists }
                    return
                }
            }
        }
    }

    @MainActor
    private func elementHasKeyboardFocus(_ element: XCUIElement, in app: XCUIApplication) -> Bool {
        let focusedPredicate = NSPredicate(format: "hasKeyboardFocus == true")
        let id = element.identifier
        if !id.isEmpty {
            let idAndFocus = NSPredicate(format: "identifier == %@ AND hasKeyboardFocus == true", id)
            switch element.elementType {
            case .textField:
                if app.textFields.matching(idAndFocus).firstMatch.exists { return true }
            case .secureTextField:
                if app.secureTextFields.matching(idAndFocus).firstMatch.exists { return true }
            case .textView:
                if app.textViews.matching(idAndFocus).firstMatch.exists { return true }
            default:
                break
            }
        }
        return element.descendants(matching: .any).matching(focusedPredicate).firstMatch.exists
    }

    @MainActor
    private func focusTextInput(_ element: XCUIElement, in app: XCUIApplication, scrollable: Bool = true) {
        XCTAssertTrue(element.waitForExistence(timeout: 5), "Text input must exist before focusing")
        if isKeyboardVisible(in: app) && elementHasKeyboardFocus(element, in: app) {
            return
        }
        for attempt in 0..<6 {
            if !element.isHittable || attempt > 0 {
                dismissSystemSavePasswordPromptIfPresent(in: app)
            }
            if scrollable && (!element.isHittable || isObstructedByKeyboard(element, in: app)) {
                let aboveViewport = element.frame.minY < 60
                dragFormInSafeRegion(in: app, scrollContentDown: aboveViewport)
            }
            if element.isHittable && (!scrollable || !isObstructedByKeyboard(element, in: app)) {
                // Tap the upper editable text line so a bottom scrollbar subview never intercepts focus.
                element.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.30)).tap()
                if waitUntil(timeout: 1.5, { isKeyboardVisible(in: app) && elementHasKeyboardFocus(element, in: app) }) {
                    return
                }
            } else if !scrollable {
                element.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.30)).tap()
                if waitUntil(timeout: 1.2, { isKeyboardVisible(in: app) && elementHasKeyboardFocus(element, in: app) }) {
                    return
                }
            }
        }
        dismissSystemSavePasswordPromptIfPresent(in: app)
        element.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.30)).tap()
        XCTAssertTrue(
            waitUntil(timeout: 3.0) { isKeyboardVisible(in: app) && elementHasKeyboardFocus(element, in: app) },
            "Target text input (\(element.identifier)) must acquire keyboard focus with software keyboard visible"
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
    private func keyboardTopRatio(in app: XCUIApplication) -> CGFloat? {
        guard app.keyboards.count > 0 else { return nil }
        let kbFrame = app.keyboards.firstMatch.frame
        let winFrame = app.windows.firstMatch.frame
        guard kbFrame.height > 10, winFrame.height > 1 else { return nil }
        var topY = kbFrame.minY
        // Include UIKit's QuickType / assistant bar above `XCUIElementTypeKeyboard` so its dark
        // chrome cannot leak into the scanned app viewport and mask a blank canvas (#139).
        for chromeId in ["SystemInputAssistantView", "inputView"] {
            let chrome = app.otherElements[chromeId].firstMatch
            guard chrome.exists else { continue }
            let frame = chrome.frame
            if frame.height > 10, frame.minY >= kbFrame.minY - 120, frame.minY < topY {
                topY = frame.minY
            }
        }
        let ratio = (topY - winFrame.minY) / winFrame.height
        return (ratio > 0.25 && ratio < 0.96) ? ratio : nil
    }

    @MainActor
    private func assertWindowNotBlank(
        _ app: XCUIApplication,
        moment: String,
        expectDarkAppearance: Bool = false
    ) {
        var shot = app.windows.firstMatch.screenshot()
        var stats = Self.analyzeViewportPixels(shot.image, keyboardTopRatio: keyboardTopRatio(in: app))
        let drawn = waitUntil(timeout: 12) {
            shot = app.windows.firstMatch.screenshot()
            stats = Self.analyzeViewportPixels(shot.image, keyboardTopRatio: keyboardTopRatio(in: app))
            guard !stats.isBlank else { return false }
            if expectDarkAppearance {
                return stats.dominantBackgroundLuma < 80
            }
            return true
        }
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = drawn ? moment : "\(moment)-BLANK"
        attachment.lifetime = .keepAlways
        add(attachment)

        if !drawn {
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = "\(moment)-ax-tree"
            tree.lifetime = .keepAlways
            add(tree)
        }

        XCTAssertFalse(stats.isBlank, "\(moment): rendered content must not be a blank/black canvas")
        if expectDarkAppearance {
            XCTAssertLessThan(
                stats.dominantBackgroundLuma,
                80,
                "\(moment): expected Dark Mode background luma < 80 (got \(stats.dominantBackgroundLuma))"
            )
        }
    }

    private struct ViewportPixelStats {
        let isBlank: Bool
        let dominantBackgroundLuma: Int
    }

    /// Keyboard-aware blank detector: inspects rows below the status bar and above any open software
    /// keyboard so keyboard chrome cannot mask a blank app viewport above it.
    private static func analyzeViewportPixels(
        _ image: UIImage,
        keyboardTopRatio: CGFloat?
    ) -> ViewportPixelStats {
        guard let cg = image.cgImage else {
            return ViewportPixelStats(isBlank: true, dominantBackgroundLuma: 255)
        }
        let width = 48, height = 96
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.interpolationQuality = .medium
            context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else {
            return ViewportPixelStats(isBlank: true, dominantBackgroundLuma: 255)
        }
        let topRow = height * 12 / 100
        let bottomRatio = min(0.96, max(0.24, (keyboardTopRatio ?? 0.96) - 0.02))
        let bottomRow = max(topRow + 1, Int(CGFloat(height) * bottomRatio))
        var luma: [Int] = []
        luma.reserveCapacity((bottomRow - topRow) * width)
        for y in topRow..<bottomRow {
            for x in 0..<width {
                let i = (y * width + x) * 4
                luma.append((Int(pixels[i]) * 299 + Int(pixels[i + 1]) * 587 + Int(pixels[i + 2]) * 114) / 1000)
            }
        }
        var counts = [Int: Int]()
        for value in luma { counts[value / 8, default: 0] += 1 }
        let background = (counts.max { $0.value < $1.value }?.key ?? 0) * 8 + 4
        let differing = luma.filter { abs($0 - background) > 24 }.count
        return ViewportPixelStats(
            isBlank: differing * 100 < luma.count,
            dominantBackgroundLuma: background
        )
    }

    private func waitUntil(timeout: TimeInterval = 8, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        } while Date() < deadline
        return false
    }
}
