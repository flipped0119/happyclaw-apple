import XCTest
import UIKit

/// Regression suite for "opening a conversation returns to neither the newest message nor the
/// position I was reading".
///
/// Each test parks the conversation on a known message row, leaves it in a different way
/// (switching sessions, backgrounding, a cold start), comes back and asserts that row is again
/// at the top of the visible area. Rows are addressed by their `chat-message-<id>` accessibility
/// identifier, so repeated text inside the demo turns cannot make an assertion pass by accident.
///
/// `--demo-long-history=N` (introduced in #39) seeds a history longer than one screen; without
/// it the demo conversation fits on a single screen, there is nothing to scroll, and the tests
/// skip rather than silently asserting nothing.
final class HappyClawScrollRestoreUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    // MARK: - Helpers

    /// The conversation's own scroll view. On iPad the sidebar is a scroll view too, so
    /// `messageScroll(app)` may be the session list instead.
    @MainActor
    private func messageScroll(_ app: XCUIApplication) -> XCUIElement {
        app.scrollViews["chat-message-scroll"]
    }

    @MainActor
    private func jumpToBottomButton(_ app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "回到底部")).firstMatch
    }

    @MainActor
    private func launchDemoChat(_ app: XCUIApplication = XCUIApplication()) -> XCUIApplication {
        // Starts without remembered anchors, so the first launch lands on the newest message.
        // The demo keeps reading positions in memory only; this debug flag writes them to disk
        // so a cold start can restore them like a signed-in account does.
        app.launchArguments = ["--demo", "--demo-long-history=400", "--reset-read-anchors", "--demo-persist-read-anchors"]
        app.launch()
        XCTAssertTrue(
            app.buttons["工作区文件与 Git 变更"].waitForExistence(timeout: 30),
            "Demo chat detail must render"
        )
        return app
    }

    @MainActor
    private func messageRows(_ app: XCUIApplication) -> [XCUIElement] {
        messageScroll(app)
            .descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "chat-message-"))
            .allElementsBoundByIndex
    }

    @MainActor
    private func messageRow(_ app: XCUIApplication, id: String) -> XCUIElement {
        messageScroll(app)
            .descendants(matching: .any)
            .matching(identifier: id)
            .firstMatch
    }

    /// The part of the scroll view that is not covered by the navigation bar.
    /// Returns `nil` when the scroll surface cannot be snapshotted (e.g. during a transient rebuild).
    @MainActor
    private func visibleBand(_ app: XCUIApplication) -> (top: CGFloat, bottom: CGFloat)? {
        guard let scrollSnap = try? messageScroll(app).snapshot(), !scrollSnap.frame.isEmpty else {
            return nil
        }
        let frame = scrollSnap.frame
        let navMaxY = (try? app.navigationBars.firstMatch.snapshot().frame.maxY) ?? frame.minY
        let top = max(frame.minY, navMaxY)
        guard frame.maxY > top else { return nil }
        return (top, frame.maxY)
    }

    /// The first row whose top edge is in the visible area, if it starts in the upper half —
    /// the row the app remembers when leaving. Returns nil while the top of the screen is
    /// covered by a row taller than half the screen, where the app would remember that row's
    /// start instead.
    @MainActor
    private func readingAnchor(_ app: XCUIApplication) -> (id: String, minY: CGFloat)? {
        guard let band = visibleBand(app) else { return nil }
        let rows: [(String, CGRect)] = messageRows(app).compactMap { row in
            guard let snap = try? row.snapshot() else { return nil }
            return (snap.identifier, snap.frame)
        }
        .filter { !$0.1.isEmpty && $0.1.maxY > band.top + 2 && $0.1.minY < band.bottom }
        .sorted { $0.1.minY < $1.1.minY }
        guard let first = rows.first(where: { $0.1.minY >= band.top - 2 }) else { return nil }
        let half = band.top + (band.bottom - band.top) / 2
        return first.1.minY <= half ? (first.0, first.1.minY) : nil
    }

    /// The reading anchor once scrolling has come to rest (same row, same place twice in a row).
    /// Samples twice, half a second apart: "at rest" is the absence of change over time, which
    /// no single query can observe.
    @MainActor
    private func settledReadingAnchor(_ app: XCUIApplication) -> (id: String, minY: CGFloat)? {
        var previous = readingAnchor(app)
        for _ in 0..<10 {
            Thread.sleep(forTimeInterval: 0.5)
            let current = readingAnchor(app)
            if let current, let previous, current.id == previous.id, abs(current.minY - previous.minY) < 1 {
                return current
            }
            previous = current
        }
        return nil
    }

    /// The newest rendered row once the conversation has settled at the bottom (sampled until
    /// two reads half a second apart agree, for the same reason as `settledReadingAnchor`).
    @MainActor
    private func settledNewestRowId(_ app: XCUIApplication) -> String? {
        _ = messageRows(app).first?.waitForExistence(timeout: 20)
        var previous: String?
        for _ in 0..<30 {
            let current = messageRows(app).last?.identifier
            if let current, current == previous { return current }
            previous = current
            Thread.sleep(forTimeInterval: 0.5)
        }
        return nil
    }

    /// Scrolls up until the conversation is parked on a row that is not the newest one.
    ///
    /// Drags along the left edge instead of calling `swipeDown()`: a swipe starting at the
    /// element's centre lands on a code block, whose own horizontal scroll view swallows the
    /// gesture and leaves the conversation exactly where it was. Drags slowly and holds at the
    /// end so the list does not keep coasting after the anchor has been sampled.
    @MainActor
    private func scrollUpToAnAnchor(_ app: XCUIApplication) -> String? {
        let scroll = messageScroll(app)
        guard scroll.waitForExistence(timeout: 20) else { return nil }
        let newestId = settledNewestRowId(app)
        for attempt in 0..<20 {
            // Big drags first to leave the bottom, then small ones to settle on a row start.
            let distance = attempt < 2 ? 0.6 : 0.2
            let start = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.06, dy: 0.3))
            let end = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.06, dy: 0.3 + distance))
            start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.3)
            if attempt >= 1, let anchor = settledReadingAnchor(app), anchor.id != newestId {
                return anchor.id
            }
        }
        return nil
    }

    /// Asserts the remembered row is back at the top of the visible area (not somewhere far
    /// away, not at the newest message). Returns its top edge so callers can compare trips.
    @MainActor
    @discardableResult
    private func assertRestored(_ app: XCUIApplication, anchorId: String, _ context: String) -> CGFloat {
        let scroll = messageScroll(app)
        XCTAssertTrue(scroll.waitForExistence(timeout: 20), "\(context): message scroll view must exist")

        // Placement lands one main-loop hop after the view appears, plus up to several retries.
        // Poll via `try? snapshot()` instead of direct `.frame` inside `XCTNSPredicateExpectation`:
        // direct `.frame` triggers multi-minute AX debug-hierarchy dumps and hard test failures
        // whenever a transient layout pass or CI CPU stall momentarily interrupts a snapshot query.
        let row = messageRow(app, id: anchorId)
        let deadline = Date().addingTimeInterval(20)
        var minY: CGFloat?
        var sampleCount = 0
        var maxSnapshotDuration: TimeInterval = 0
        while Date() < deadline {
            sampleCount += 1
            let sampleStart = Date()
            if let scrollSnap = try? scroll.snapshot(),
               !scrollSnap.frame.isEmpty,
               let rowSnap = try? row.snapshot(),
               !rowSnap.frame.isEmpty {
                let navMaxY = (try? app.navigationBars.firstMatch.snapshot().frame.maxY) ?? scrollSnap.frame.minY
                let top = max(scrollSnap.frame.minY, navMaxY)
                let bottom = scrollSnap.frame.maxY
                let half = top + (bottom - top) / 2
                // `scrollTo(_, anchor: .top)` aligns the row with the list's top content
                // edge, which sits a little under the header bar after a fresh build.
                if bottom > top && rowSnap.frame.minY >= top - 32 && rowSnap.frame.minY <= half {
                    minY = rowSnap.frame.minY
                    break
                }
            }
            maxSnapshotDuration = max(maxSnapshotDuration, Date().timeIntervalSince(sampleStart))
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }

        if minY == nil {
            print(
                "assertRestored(\(context)) timed out after \(sampleCount) samples "
                    + "(maxSnapshotDuration=\(String(format: "%.2fs", maxSnapshotDuration)))"
            )
            dumpRows(app, context)
        }
        XCTAssertNotNil(
            minY,
            "\(context): “\(anchorId)” is not at the top of the visible area "
                + "(samples=\(sampleCount), maxSnapshot=\(String(format: "%.2fs", maxSnapshotDuration)))"
        )
        XCTAssertTrue(jumpToBottomButton(app).exists, "\(context): landed at the newest message instead of the history")
        return minY ?? .nan
    }

    /// Prints where the list ended up when an assertion fails, so CI logs show it.
    @MainActor
    private func dumpRows(_ app: XCUIApplication, _ context: String) {
        let scrollFrame = (try? messageScroll(app).snapshot().frame) ?? .zero
        let navMaxY = (try? app.navigationBars.firstMatch.snapshot().frame.maxY) ?? scrollFrame.minY
        let band = (top: max(scrollFrame.minY, navMaxY), bottom: scrollFrame.maxY)
        print("Visible rows (\(context)): scroll=\(scrollFrame) band=\(band)")
        for row in messageRows(app) {
            if let snap = try? row.snapshot() {
                print("  \(snap.identifier) \(snap.frame)")
            }
        }
    }

    /// Sends the app to the background via the Home button and waits until it reaches either
    /// `.runningBackground` or `.runningBackgroundSuspended` (the simulator can transition straight
    /// to suspended under CI load, and SpringBoard can occasionally drop the first synthetic Home
    /// press while busy).
    @MainActor
    private func sendToBackground(_ app: XCUIApplication) {
        let backgrounded = NSPredicate(
            format: "state == %@ OR state == %@",
            NSNumber(value: XCUIApplication.State.runningBackground.rawValue),
            NSNumber(value: XCUIApplication.State.runningBackgroundSuspended.rawValue)
        )
        XCUIDevice.shared.press(.home)
        let firstWait = XCTWaiter().wait(
            for: [XCTNSPredicateExpectation(predicate: backgrounded, object: app)],
            timeout: 6
        )
        if firstWait != .completed && app.state == .runningForeground {
            print("sendToBackground: first Home press left app in foreground (state=\(app.state.rawValue)); retrying")
            XCUIDevice.shared.press(.home)
            let secondWait = XCTWaiter().wait(
                for: [XCTNSPredicateExpectation(predicate: backgrounded, object: app)],
                timeout: 15
            )
            if secondWait != .completed {
                print("sendToBackground: retry wait finished with result=\(secondWait.rawValue) state=\(app.state.rawValue)")
            }
        }
        let finalState = app.state
        XCTAssertTrue(
            finalState == .runningBackground || finalState == .runningBackgroundSuspended,
            "App must reach the background (actual state rawValue=\(finalState.rawValue))"
        )
    }

    /// Delay before confirming that an un-snapshottable `newest` row on a mounted `ScrollView`
    /// is genuinely gone rather than briefly recycled during a single-frame `LazyVStack` reload.
    private static let missingNewestReconfirmDelay: TimeInterval = 0.25

    private enum BottomRestSample {
        case restingAtBottom
        case jumpButtonAppeared(label: String)
        case surfaceUnmountedOrLoading
        case driftedOffScreen(newestFrame: CGRect, band: (top: CGFloat, bottom: CGFloat))
        case missingNewestRowAfterReconfirm(band: (top: CGFloat, bottom: CGFloat))
    }

    private struct BottomStabilityResult {
        let passed: Bool
        let failureReason: String?
        let postLandingTeardowns: Int
    }

    /// Snapshot-safe classification of the bottom resting state. Checks `messageScroll` *first* so
    /// a legitimate `ScrollView` teardown/remount (`surfaceUnmountedOrLoading`, where the scroll
    /// container itself cannot be snapshotted while the jump button stays hidden) is kept distinct
    /// from the newest row drifting off-screen or being recycled by `LazyVStack` while the scroll
    /// surface remains mounted.
    ///
    /// When the scroll surface is mounted but `newest` cannot be snapshotted on the first read,
    /// confirms once after `missingNewestReconfirmDelay` so a transient single-frame row reload
    /// does not trigger a false-positive failure, and reports `.missingNewestRowAfterReconfirm`
    /// distinctly from a materialized off-screen frame (`.driftedOffScreen`).
    @MainActor
    private func sampleNewestRowRestingAtBottom(
        _ app: XCUIApplication,
        newest: XCUIElement,
        jumpButton: XCUIElement,
        confirmMissingNewest: Bool = true
    ) -> BottomRestSample {
        if jumpButton.exists {
            return .jumpButtonAppeared(label: jumpButton.label)
        }
        guard let scrollSnap = try? messageScroll(app).snapshot(),
              !scrollSnap.frame.isEmpty
        else { return .surfaceUnmountedOrLoading }
        let scrollFrame = scrollSnap.frame
        let navMaxY = (try? app.navigationBars.firstMatch.snapshot().frame.maxY) ?? scrollFrame.minY
        let top = max(scrollFrame.minY, navMaxY)
        let bottom = scrollFrame.maxY
        guard bottom > top else { return .surfaceUnmountedOrLoading }
        guard let newestSnap = try? newest.snapshot(), !newestSnap.frame.isEmpty else {
            if confirmMissingNewest {
                RunLoop.current.run(until: Date().addingTimeInterval(Self.missingNewestReconfirmDelay))
                return sampleNewestRowRestingAtBottom(
                    app,
                    newest: newest,
                    jumpButton: jumpButton,
                    confirmMissingNewest: false
                )
            }
            return .missingNewestRowAfterReconfirm(band: (top, bottom))
        }
        if newestSnap.frame.maxY > top && newestSnap.frame.minY < bottom {
            return .restingAtBottom
        }
        return .driftedOffScreen(newestFrame: newestSnap.frame, band: (top, bottom))
    }

    /// Verifies that the newest row settles at the bottom and stays there for `stableFor` unbroken
    /// seconds without ever showing the jump-to-bottom button or drifting away after landing.
    ///
    /// Only a transient `ScrollView` teardown/remount (at most `maxPostLandingTeardowns` — e.g.
    /// the single foreground `rebuildScrollSurface(forceBottom: true)` if the first poll ran before
    /// `scenePhase == .active`) resets the stability timer. Any `jumpButton.exists` appearance or
    /// post-landing off-screen drift fails immediately so a later rebuild cannot mask a bug.
    @MainActor
    private func verifyContinuouslyAtBottom(
        _ app: XCUIApplication,
        newest: XCUIElement,
        jumpButton: XCUIElement,
        stableFor: TimeInterval,
        timeout: TimeInterval,
        maxPostLandingTeardowns: Int = 1
    ) -> BottomStabilityResult {
        let deadline = Date().addingTimeInterval(timeout)
        var stableSince: Date?
        var hasLandedOnCurrentSurface = false
        var postLandingTeardowns = 0
        var lastStateDescription = "no samples"
        while Date() < deadline {
            switch sampleNewestRowRestingAtBottom(app, newest: newest, jumpButton: jumpButton) {
            case .restingAtBottom:
                hasLandedOnCurrentSurface = true
                lastStateDescription = "restingAtBottom"
                if let start = stableSince {
                    if Date().timeIntervalSince(start) >= stableFor {
                        return BottomStabilityResult(
                            passed: true,
                            failureReason: nil,
                            postLandingTeardowns: postLandingTeardowns
                        )
                    }
                } else {
                    stableSince = Date()
                }
            case let .jumpButtonAppeared(label):
                return BottomStabilityResult(
                    passed: false,
                    failureReason: "jump-to-bottom button appeared (label=\(label), postLandingTeardowns=\(postLandingTeardowns))",
                    postLandingTeardowns: postLandingTeardowns
                )
            case .surfaceUnmountedOrLoading:
                lastStateDescription = "surfaceUnmountedOrLoading"
                if hasLandedOnCurrentSurface {
                    postLandingTeardowns += 1
                    hasLandedOnCurrentSurface = false
                    if postLandingTeardowns > maxPostLandingTeardowns {
                        return BottomStabilityResult(
                            passed: false,
                            failureReason: "scroll surface tore down \(postLandingTeardowns) times after landing (max \(maxPostLandingTeardowns))",
                            postLandingTeardowns: postLandingTeardowns
                        )
                    }
                }
                stableSince = nil
            case let .driftedOffScreen(newestFrame, band):
                lastStateDescription = "driftedOffScreen(newest=\(newestFrame), band=\(band))"
                if hasLandedOnCurrentSurface {
                    return BottomStabilityResult(
                        passed: false,
                        failureReason: "newest row left visible band after landing (newest=\(newestFrame), band=\(band), postLandingTeardowns=\(postLandingTeardowns))",
                        postLandingTeardowns: postLandingTeardowns
                    )
                }
                stableSince = nil
            case let .missingNewestRowAfterReconfirm(band):
                lastStateDescription = "missingNewestRowAfterReconfirm(band=\(band))"
                if hasLandedOnCurrentSurface {
                    return BottomStabilityResult(
                        passed: false,
                        failureReason: "newest row still missing after \(Self.missingNewestReconfirmDelay)s reconfirm while scroll view stayed mounted (band=\(band), postLandingTeardowns=\(postLandingTeardowns))",
                        postLandingTeardowns: postLandingTeardowns
                    )
                }
                stableSince = nil
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        return BottomStabilityResult(
            passed: false,
            failureReason: "timed out waiting for \(stableFor)s continuous stability (last=\(lastStateDescription), postLandingTeardowns=\(postLandingTeardowns))",
            postLandingTeardowns: postLandingTeardowns
        )
    }

    /// Leaves the app in the background for `seconds`. The sleep is the point of the test —
    /// the time spent away — not a wait for some condition.
    @MainActor
    private func backgroundAndReturn(_ app: XCUIApplication, seconds: TimeInterval) {
        sendToBackground(app)
        Thread.sleep(forTimeInterval: seconds)
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30), "App must return to the foreground")
    }

    // MARK: - Tests

    /// Switch to another session and come back to the first one.
    @MainActor
    func testSwitchingSessionsAndReturningRestoresReadingPosition() throws {
        try XCTSkipIf(
            UIDevice.current.userInterfaceIdiom == .pad,
            "Uses the compact iPhone list→detail stack to leave and re-enter the session"
        )
        let app = launchDemoChat()
        let sessionName = app.navigationBars.firstMatch.identifier
        try XCTSkipIf(sessionName.isEmpty, "Chat detail exposes no session title to find it again")
        guard let anchor = scrollUpToAnAnchor(app) else {
            throw XCTSkip("Demo history is shorter than one screen; nothing to scroll")
        }

        let back = app.navigationBars.buttons.element(boundBy: 0)
        XCTAssertTrue(back.waitForExistence(timeout: 10), "Back button must exist on the pushed chat detail")
        back.tap()
        XCTAssertTrue(app.cells.firstMatch.waitForExistence(timeout: 15), "Session list must render")

        let sessionRows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "feed-session-"))
        let original = sessionRows.matching(NSPredicate(format: "label CONTAINS %@", sessionName)).firstMatch
        let other = sessionRows.matching(NSPredicate(format: "NOT (label CONTAINS %@)", sessionName)).firstMatch
        XCTAssertTrue(original.waitForExistence(timeout: 10), "The session we left must be in the list")
        try XCTSkipUnless(other.exists, "Demo has only one session")

        other.tap()
        XCTAssertTrue(app.buttons["工作区文件与 Git 变更"].waitForExistence(timeout: 15), "Other session must open")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(original.waitForExistence(timeout: 15), "Session list must render again")
        original.tap()
        XCTAssertTrue(app.buttons["工作区文件与 Git 变更"].waitForExistence(timeout: 15), "The first session must open again")

        assertRestored(app, anchorId: anchor, "After visiting another session and coming back")
    }

    /// Background the app and bring it back — twice, and the position must not creep.
    @MainActor
    func testBackgroundResumeRestoresReadingPositionWithoutDrift() throws {
        let app = launchDemoChat()
        guard let anchor = scrollUpToAnAnchor(app) else {
            throw XCTSkip("Demo history is shorter than one screen; nothing to scroll")
        }

        backgroundAndReturn(app, seconds: 8)
        let first = assertRestored(app, anchorId: anchor, "After the first background trip")
        backgroundAndReturn(app, seconds: 8)
        let second = assertRestored(app, anchorId: anchor, "After the second background trip")
        XCTAssertEqual(first, second, accuracy: 4, "Reading position drifted between two background trips")
    }

    /// Quit and relaunch — the anchor is persisted, so it survives a cold start.
    ///
    /// Goes to the home screen first: that is what a real cold start looks like (the app is
    /// backgrounded, then reclaimed or swiped away), and `terminate()` on its own kills the
    /// process outright without ever delivering `scenePhase == .background`. An app killed
    /// while in the foreground — a crash, or an OOM with the app on screen — does lose the
    /// position; that is the one gap in this design.
    @MainActor
    func testColdStartRestoresReadingPosition() throws {
        let app = launchDemoChat()
        guard let anchor = scrollUpToAnAnchor(app) else {
            throw XCTSkip("Demo history is shorter than one screen; nothing to scroll")
        }

        relaunchKeepingAnchors(app)
        assertRestored(app, anchorId: anchor, "After a cold start")
    }

    /// Home, then quit, then launch again with the remembered anchors kept.
    @MainActor
    private func relaunchKeepingAnchors(_ app: XCUIApplication, extraArguments: [String] = []) {
        sendToBackground(app)
        // The anchor is written from the scene-phase change; give that main-actor work a moment
        // to finish before the process is killed. There is no UI signal to wait on.
        Thread.sleep(forTimeInterval: 1)
        app.terminate()
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 30), "App must terminate before relaunching")
        app.launchArguments.removeAll { $0 == "--reset-read-anchors" }
        app.launchArguments += extraArguments
        app.launch()
        XCTAssertTrue(
            app.buttons["工作区文件与 Git 变更"].waitForExistence(timeout: 30),
            "Chat detail must render again after the cold start"
        )
    }

    /// Staying at the bottom must NOT pin an anchor — a later visit shows the newest message
    /// and keeps the jump-to-bottom button hidden even after the initial settle loop completes.
    @MainActor
    func testStayingAtBottomReturnsToNewestMessage() throws {
        let app = launchDemoChat()
        let newestId = try XCTUnwrap(settledNewestRowId(app), "Demo conversation must render messages")

        backgroundAndReturn(app, seconds: 5)

        let newest = messageRow(app, id: newestId)
        let jumpButton = jumpToBottomButton(app)
        // Require a continuous 4.0s unbroken window (exceeding the 2.4s settle budget even under CI
        // load): any `jumpButton.exists` appearance or post-landing drift fails immediately, while
        // at most one transient `ScrollView` teardown/remount from foreground recovery resets cleanly.
        let stability = verifyContinuouslyAtBottom(
            app,
            newest: newest,
            jumpButton: jumpButton,
            stableFor: 4.0,
            timeout: 25.0
        )
        if !stability.passed {
            dumpRows(app, "Resuming at the bottom")
        }
        XCTAssertTrue(
            stability.passed,
            "Resuming at the bottom must keep the newest message visible and jump-to-bottom hidden after settling: "
                + "\(stability.failureReason ?? "unknown") "
                + "(postLandingTeardowns=\(stability.postLandingTeardowns), "
                + "jumpLabel=\(jumpButton.exists ? jumpButton.label : "none"), "
                + "newest=\((try? newest.snapshot()).map { "\($0.frame)" } ?? "missing"), band=\(visibleBand(app).map { "\($0)" } ?? "missing"))"
        )
    }

    /// Tapping "jump to bottom" while a remembered anchor is still being restored must win:
    /// the pending restore must not pull the list back up into the history afterwards.
    ///
    /// The restore is normally over in well under a second, too fast to act inside. A cold start
    /// with `--demo-slow-anchor-restore` (debug builds only) stretches its retry window twenty
    /// times: the first jump to the anchor lands after about 1.6 s and the geometry check that
    /// would re-aim at it runs about 5 s later. The tap happens in between; without the
    /// cancellation, that check finds the anchor off screen and scrolls back up to it.
    @MainActor
    func testJumpToBottomDuringRestoreStaysAtNewestMessage() throws {
        let app = launchDemoChat()
        let newestId = try XCTUnwrap(settledNewestRowId(app), "Demo conversation must render messages")
        guard scrollUpToAnAnchor(app) != nil else {
            throw XCTSkip("Demo history is shorter than one screen; nothing to scroll")
        }

        relaunchKeepingAnchors(app, extraArguments: ["--demo-slow-anchor-restore"])
        // The button appears once the first jump has moved the list off the bottom.
        let jumpToBottom = jumpToBottomButton(app)
        XCTAssertTrue(jumpToBottom.waitForExistence(timeout: 15), "Jump-to-bottom must show while restoring the history")
        jumpToBottom.tap()

        let newest = messageRow(app, id: newestId)
        let onScreen = NSPredicate { _, _ in
            guard let band = self.visibleBand(app),
                  let snap = try? newest.snapshot(),
                  !snap.frame.isEmpty
            else { return false }
            return snap.frame.maxY > band.top && snap.frame.minY < band.bottom
        }
        let landed = XCTNSPredicateExpectation(predicate: onScreen, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [landed], timeout: 10), .completed, "Newest message must be on screen after jumping to the bottom")

        // Outlast the whole stretched restore (about 1.6 + 5 + 3 × 3.2 s): a restore that was not
        // cancelled would move the list away from the newest message within this window.
        let leftBottom = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !onScreen.evaluate(with: nil) }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [leftBottom], timeout: 18), .timedOut, "The list left the newest message after jumping to the bottom")
        if !onScreen.evaluate(with: nil) { dumpRows(app, "After jumping to the bottom during a restore") }
        XCTAssertTrue(onScreen.evaluate(with: nil), "Newest message must still be on screen after the restore window")
    }

    /// Scrolling into history persists a reading anchor; tapping "jump to bottom" must clear that
    /// anchor so leaving (switching sessions on iPhone and cold-starting on both iPhone and iPad)
    /// returns to the newest message rather than the pre-jump history row.
    @MainActor
    func testJumpToBottomThenLeaveAndReturnStaysAtNewestMessage() throws {
        let app = launchDemoChat()
        let sessionName = app.navigationBars.firstMatch.identifier
        let newestId = try XCTUnwrap(settledNewestRowId(app), "Demo conversation must render messages")
        guard scrollUpToAnAnchor(app) != nil else {
            throw XCTSkip("Demo history is shorter than one screen; nothing to scroll")
        }

        let jumpToBottom = jumpToBottomButton(app)
        XCTAssertTrue(jumpToBottom.waitForExistence(timeout: 10), "Jump-to-bottom button must show while parked in history")
        jumpToBottom.tap()

        let newest = messageRow(app, id: newestId)
        let landedAtBottom = NSPredicate { _, _ in
            guard !jumpToBottom.exists,
                  let band = self.visibleBand(app),
                  let snap = try? newest.snapshot(),
                  !snap.frame.isEmpty
            else { return false }
            return snap.frame.maxY > band.top && snap.frame.minY < band.bottom
        }
        XCTAssertEqual(
            XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: landedAtBottom, object: nil)], timeout: 12),
            .completed,
            "Tapping jump-to-bottom must return to the newest message and hide the button"
        )

        // On compact iPhone, leave by switching to another session and coming back.
        if UIDevice.current.userInterfaceIdiom != .pad, !sessionName.isEmpty {
            let back = app.navigationBars.buttons.element(boundBy: 0)
            XCTAssertTrue(back.waitForExistence(timeout: 10), "Back button must exist on pushed chat detail")
            back.tap()
            XCTAssertTrue(app.cells.firstMatch.waitForExistence(timeout: 15), "Session list must render")

            let sessionRows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "feed-session-"))
            let original = sessionRows.matching(NSPredicate(format: "label CONTAINS %@", sessionName)).firstMatch
            let other = sessionRows.matching(NSPredicate(format: "NOT (label CONTAINS %@)", sessionName)).firstMatch
            XCTAssertTrue(original.waitForExistence(timeout: 10), "Original session must appear in session list")
            if other.exists {
                other.tap()
                XCTAssertTrue(app.buttons["工作区文件与 Git 变更"].waitForExistence(timeout: 15), "Other session must open")
                app.navigationBars.buttons.element(boundBy: 0).tap()
                XCTAssertTrue(original.waitForExistence(timeout: 15), "Session list must render again")
            }
            original.tap()
            XCTAssertTrue(app.buttons["工作区文件与 Git 变更"].waitForExistence(timeout: 15), "Original session must reopen")

            let returnedAtBottom = XCTWaiter().wait(
                for: [XCTNSPredicateExpectation(predicate: landedAtBottom, object: nil)],
                timeout: 15
            )
            if returnedAtBottom != .completed { dumpRows(app, "After jump-to-bottom + session switch") }
            XCTAssertEqual(
                returnedAtBottom,
                .completed,
                "Returning after jump-to-bottom + session switch must land on the newest message"
            )
            // Ensure no delayed anchor restore pulls the list back into history after landing.
            let leftAfterSwitch = XCTNSPredicateExpectation(
                predicate: NSPredicate { _, _ in !landedAtBottom.evaluate(with: nil) },
                object: nil
            )
            XCTAssertEqual(
                XCTWaiter().wait(for: [leftAfterSwitch], timeout: 2.5),
                .timedOut,
                "Returning after jump-to-bottom + session switch must stay at the newest message"
            )
        }

        // On both iPhone and iPad, cold-starting must also stay at the newest message (anchor cleared on disk).
        relaunchKeepingAnchors(app)
        let relaunchedNewest = messageRow(app, id: newestId)
        let relaunchedJump = jumpToBottomButton(app)
        let relaunchedAtBottom = NSPredicate { _, _ in
            guard !relaunchedJump.exists,
                  let band = self.visibleBand(app),
                  let snap = try? relaunchedNewest.snapshot(),
                  !snap.frame.isEmpty
            else { return false }
            return snap.frame.maxY > band.top && snap.frame.minY < band.bottom
        }
        let coldResult = XCTWaiter().wait(
            for: [XCTNSPredicateExpectation(predicate: relaunchedAtBottom, object: nil)],
            timeout: 20
        )
        if coldResult != .completed { dumpRows(app, "After jump-to-bottom + cold start") }
        XCTAssertEqual(
            coldResult,
            .completed,
            "Cold start after tapping jump-to-bottom must land on the newest message, not the old history anchor"
        )
        let leftAfterColdStart = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in !relaunchedAtBottom.evaluate(with: nil) },
            object: nil
        )
        XCTAssertEqual(
            XCTWaiter().wait(for: [leftAfterColdStart], timeout: 2.5),
            .timedOut,
            "Cold start after tapping jump-to-bottom must stay at the newest message without snapping back to history"
        )
    }
}
