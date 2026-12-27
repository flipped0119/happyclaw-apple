import CoreGraphics
import HappyClawChatUI
import Foundation
import Observation
import Testing
import HappyClawCore
import HappyClawKit
@testable import HappyClawFeatures

/// Records the commands the controller issues and serves geometry the test sets.
@MainActor
private final class FakeViewportAdapter: ChatListViewportAdapter {
    enum Command: Equatable {
        case bottom(animated: Bool)
        case row(String, ChatScrollAnchor, animated: Bool)
        case rebuild
    }

    var commands: [Command] = []
    var distanceFromBottom: CGFloat? = 0
    var measuredContentHeight: Int? = 4_000
    var viewportOverlapsContent: Bool? = true
    var hasVisibleRows = true
    var onScreen: Set<String> = []
    var aligned: Set<String> = []
    var topVisible: String?
    var resetCount = 0

    func scrollToBottom(animated: Bool) { commands.append(.bottom(animated: animated)) }
    func scrollTo(_ messageId: String, anchor: ChatScrollAnchor, animated: Bool) {
        commands.append(.row(messageId, anchor, animated: animated))
    }
    /// Set to model a remounting engine: the rebuild returns `true` and the new surface reports
    /// `.mount` on a later main-actor turn, as SwiftUI's `onAppear` does.
    var onRemount: (() -> Void)?
    @discardableResult
    func rebuildSurface() -> Bool {
        commands.append(.rebuild)
        guard let onRemount else { return false }
        Task { @MainActor in onRemount() }
        return true
    }
    func isOnScreen(_ messageId: String) -> Bool { onScreen.contains(messageId) }
    func isAnchorAligned(_ messageId: String) -> Bool { aligned.contains(messageId) }
    func topVisibleId(in messages: [ChatMessage]) -> String? { topVisible }
    func resetMeasurements() { resetCount += 1 }

    /// The viewport sits flush at the bottom with the tail row on screen.
    func showBottom(tailId: String) {
        distanceFromBottom = 0
        viewportOverlapsContent = true
        hasVisibleRows = true
        onScreen.insert(tailId)
    }

    /// Content exists but no row is on screen.
    func showBlank() {
        distanceFromBottom = nil
        viewportOverlapsContent = false
        hasVisibleRows = false
        onScreen = []
    }
}

@MainActor
private final class Harness {
    let clock = ManualTestClock()
    let controller: ChatScrollController
    let adapter = FakeViewportAdapter()
    var messages: [ChatMessage]
    var placementTarget: HCChatScrollPolicy.InitialPlacement = .bottom
    var streaming = false
    var remembered: [(String?, String)] = []
    let sessionKey = "ws:test#agent:a"

    init(count: Int = 20) {
        messages = (0..<count).map { Harness.message("m\($0)") }
        controller = ChatScrollController(clock: clock)
        controller.attach(adapter)
        controller.environment = ChatScrollEnvironment(
            messages: { [unowned self] in self.messages },
            activeSessionKey: { [unowned self] in self.sessionKey },
            hasTrailingNonMessageContent: { false },
            isStreaming: { [unowned self] in self.streaming },
            initialPlacement: { [unowned self] _ in self.placementTarget },
            rememberAnchor: { [unowned self] id, key in self.remembered.append((id, key)) },
            messagesForSession: { [unowned self] _ in self.messages },
            reduceMotion: { false }
        )
        adapter.showBottom(tailId: tailId)
        controller.handle(.sceneBecameActive)
    }

    var tailId: String { messages.last!.id }

    static func message(_ id: String) -> ChatMessage {
        ChatMessage(
            id: id,
            chatJid: "ws:test",
            sender: "assistant",
            senderName: "HappyClaw",
            content: "row \(id)",
            timestamp: "2026-12-07T00:00:00Z",
            isFromMe: false
        )
    }

    /// Mounts the session and lets the initial bottom settle finish.
    func mountSettled() async {
        controller.handle(.mount(sessionKey: sessionKey))
        await clock.run(for: .seconds(1))
        adapter.commands.removeAll()
    }
}

@MainActor
@Suite("ChatScrollController intents")
struct ChatScrollControllerTests {
    @Test("initial: lands on the newest message without animation and settles")
    func initialSettlesAtBottom() async {
        let h = Harness()
        h.controller.perform(.initial)
        #expect(h.adapter.commands.first == .bottom(animated: false))
        #expect(h.controller.isSettlingToBottom)
        await h.clock.run(for: .milliseconds(600))
        #expect(!h.controller.isSettlingToBottom)
        #expect(h.controller.followLatch.isFollowing)
        #expect(h.controller.hasSettledInitialScroll)
        #expect(h.controller.rebuildCount == 0)
    }

    @Test("restoreAnchor: aims at the remembered row, verifies it, and stops following")
    func restoreAnchorLands() async {
        let h = Harness()
        h.adapter.onScreen = ["m5"]
        h.adapter.aligned = ["m5"]
        h.controller.perform(.restoreAnchor(messageId: "m5"))
        #expect(h.adapter.commands == [.row("m5", .top, animated: false)])
        #expect(h.controller.isRestoringAnchor)
        #expect(!h.controller.followLatch.isFollowing)
        await h.clock.run(for: .seconds(2))
        #expect(!h.controller.isRestoringAnchor)
        #expect(h.adapter.commands.allSatisfy { $0 == .row("m5", .top, animated: false) })
        #expect(!h.controller.followLatch.isFollowing)
    }

    @Test("restoreAnchor: a row that never shows up falls back to the bottom")
    func restoreAnchorFallsBack() async {
        let h = Harness()
        h.adapter.showBlank()
        h.controller.perform(.restoreAnchor(messageId: "m5"))
        await h.clock.run(for: .seconds(4))
        #expect(!h.controller.isRestoringAnchor)
        #expect(h.adapter.commands.contains(.bottom(animated: false)))
    }

    @Test("followBottom: animates, counts the action, clears unread and the saved anchor")
    func followBottomJumps() async {
        let h = Harness()
        await h.mountSettled()
        h.controller.perform(.reading)
        h.controller.perform(.followBottom)
        #expect(h.adapter.commands.first == .bottom(animated: true))
        #expect(h.controller.scrollActionCount == 1)
        #expect(h.controller.followLatch.isFollowing)
        #expect(h.controller.unseenCount == 0)
        #expect(h.remembered.last.map { $0.0 == nil && $0.1 == h.sessionKey } == true)
        await h.clock.run(for: .seconds(1))
        #expect(!h.controller.isSettlingToBottom)
    }

    @Test("reading: stops following and cancels a placement still landing")
    func readingCancelsPlacement() async {
        let h = Harness()
        h.controller.perform(.initial)
        #expect(h.controller.isSettlingToBottom)
        h.controller.perform(.reading)
        #expect(!h.controller.isSettlingToBottom)
        #expect(!h.controller.followLatch.isFollowing)
        let issued = h.adapter.commands.count
        await h.clock.run(for: .seconds(2))
        #expect(h.adapter.commands.count == issued)
    }

    @Test("jump: animates to the row centered and holds re-pinning off until it lands")
    func jumpCentersRow() async {
        let h = Harness()
        await h.mountSettled()
        h.controller.perform(.jump(messageId: "m3"))
        await h.clock.settle()
        #expect(h.adapter.commands == [.row("m3", .center, animated: true)])
        #expect(h.controller.isProgrammaticJump)
        #expect(!h.controller.followLatch.isFollowing)
        await h.clock.advance(by: .milliseconds(ChatScrollController.jumpSettleDelayMs - 10))
        #expect(h.controller.isProgrammaticJump)
        await h.clock.advance(by: .milliseconds(10))
        #expect(!h.controller.isProgrammaticJump)
    }

    @Test("searchJump: a jump that lands in blank space retries once without animation")
    func searchJumpRetries() async {
        let h = Harness()
        await h.mountSettled()
        h.controller.perform(.searchJump(messageId: "m3"))
        h.adapter.showBlank()
        await h.clock.settle()
        await h.clock.advance(by: .milliseconds(ChatScrollController.jumpSettleDelayMs))
        #expect(h.adapter.commands == [.row("m3", .center, animated: true), .row("m3", .center, animated: false)])
        #expect(h.controller.isProgrammaticJump)
        await h.clock.advance(by: .milliseconds(ChatScrollController.jumpRetrySettleDelayMs))
        #expect(!h.controller.isProgrammaticJump)
    }

    @Test("searchJump: a visible landing keeps its position")
    func searchJumpKeepsVisibleLanding() async {
        let h = Harness()
        await h.mountSettled()
        h.controller.perform(.searchJump(messageId: "m3"))
        await h.clock.settle()
        await h.clock.advance(by: .milliseconds(ChatScrollController.jumpSettleDelayMs))
        #expect(h.adapter.commands == [.row("m3", .center, animated: true)])
        #expect(!h.controller.isProgrammaticJump)
    }

    @Test("prependOlder: keeps the row the reader was looking at pinned to the top")
    func prependOlderKeepsRow() async {
        let h = Harness()
        await h.mountSettled()
        h.messages.insert(Harness.message("older"), at: 0)
        h.controller.perform(.prependOlder(anchorId: "m0"))
        #expect(h.adapter.commands == [.row("m0", .top, animated: false)])
    }

    @Test("keyboardShown: follows the composer only when near the bottom, after the keyboard frame")
    func keyboardShownFollows() async {
        let h = Harness()
        await h.mountSettled()
        h.controller.handle(.keyboardChanged(isActive: true))
        #expect(h.adapter.commands.isEmpty)
        await h.clock.settle()
        await h.clock.advance(by: .milliseconds(ChatScrollController.keyboardFollowDelayMs))
        #expect(h.adapter.commands == [.bottom(animated: true)])

        h.adapter.commands.removeAll()
        h.controller.perform(.reading)
        h.controller.handle(.bucketChanged(.init(isWithinReArm: false, isFarFromBottom: true, isStranded: false)))
        h.controller.handle(.keyboardChanged(isActive: true))
        await h.clock.run(for: .milliseconds(300))
        #expect(!h.adapter.commands.contains(.bottom(animated: true)))
    }

    @Test("foregroundRecover(following): settles at the bottom in place, without a rebuild")
    func foregroundRecoverFollowing() async {
        let h = Harness()
        await h.mountSettled()
        h.controller.handle(.sceneEnteredBackground)
        h.controller.handle(.sceneBecameActive)
        #expect(h.adapter.commands.first == .bottom(animated: false))
        await h.clock.run(for: .seconds(1))
        #expect(h.controller.followLatch.isFollowing)
        #expect(h.controller.rebuildCount == 0)
        #expect(!h.adapter.commands.contains(.rebuild))
    }

    @Test("foregroundRecover(reading): a blank viewport is rebuilt in place and re-anchored")
    func foregroundRecoverReadingRebuilds() async {
        let h = Harness()
        await h.mountSettled()
        h.placementTarget = .anchor(messageId: "m5")
        h.controller.perform(.reading)
        h.adapter.showBlank()
        h.controller.perform(.foregroundRecover(followingBottom: false))
        #expect(h.controller.isVerifyingForeground)
        let waits = HCChatScrollPolicy.foregroundVerifyMaxAttempts * HCChatScrollPolicy.foregroundVerifyIntervalMs
        await h.clock.run(for: .milliseconds(waits + 200))
        #expect(h.controller.rebuildCount == 1)
        #expect(h.adapter.commands.first == .rebuild)
        #expect(h.adapter.commands.dropFirst().first == .row("m5", .top, animated: false))
        #expect(h.controller.isRestoringAnchor)
    }

    @Test("foregroundRecover(reading): visible rows keep the reader's position untouched")
    func foregroundRecoverReadingKeepsVisible() async {
        let h = Harness()
        await h.mountSettled()
        h.controller.perform(.reading)
        h.controller.perform(.foregroundRecover(followingBottom: false))
        await h.clock.run(for: .seconds(1))
        #expect(h.adapter.commands.isEmpty)
        #expect(h.controller.rebuildCount == 0)
        #expect(!h.controller.isVerifyingForeground)
    }

    @Test("recoverStranded: settles outside a recovery window, rebuilds inside one")
    func recoverStranded() async {
        let h = Harness()
        await h.mountSettled()
        h.adapter.showBlank()
        h.controller.perform(.recoverStranded)
        #expect(h.controller.rebuildCount == 0)
        #expect(h.adapter.commands.contains(.bottom(animated: false)))

        let h2 = Harness()
        await h2.mountSettled()
        // Returning to the foreground opens a recovery window: a viewport that comes back
        // blank is rebuilt in place instead of being nudged.
        h2.controller.handle(.sceneEnteredBackground)
        h2.adapter.showBlank()
        h2.controller.handle(.sceneBecameActive)
        await h2.clock.run(for: .seconds(10))
        // Rebuilds stay bounded by the shared budget, then the controller gives up settling.
        #expect(h2.adapter.commands.contains(.rebuild))
        #expect((1...HCChatSurfaceRecoveryArbitrator().maxConsecutiveRebuilds).contains(h2.controller.rebuildCount))
        #expect(!h2.controller.isSettlingToBottom)
    }

    @Test("repinAfterMeasurement: re-pins while following until the bottom is flush again")
    func repinUntilFlush() async {
        let h = Harness()
        await h.mountSettled()
        h.adapter.distanceFromBottom = 200
        h.controller.handle(.bucketChanged(.init(isWithinReArm: false, isFarFromBottom: true, isStranded: false)))
        await h.clock.settle()
        #expect(h.controller.isRepinning)
        #expect(h.adapter.commands.first == .bottom(animated: false))
        h.adapter.distanceFromBottom = 0
        await h.clock.advance(by: .milliseconds(HCChatScrollPolicy.repinCheckIntervalMs))
        #expect(!h.controller.isRepinning)
        #expect(h.controller.isWithinReArmOfBottom)
    }

    @Test("Back-to-back repins never let a cancelled first task clear the second task handle")
    func backToBackRepinStaleDeferCannotClearNewTask() async {
        let h = Harness()
        await h.mountSettled()
        h.adapter.distanceFromBottom = 200
        h.controller.perform(.repinAfterMeasurement)
        await h.clock.settle()
        #expect(h.controller.isRepinning)
        // Second re-pin supersedes the first while the first is still sleeping.
        h.controller.perform(.repinAfterMeasurement)
        await h.clock.settle()
        // The first task has unwound its stale cleanup; the second must still own the handle.
        #expect(h.controller.isRepinning)
        #expect(h.clock.pendingSleepers == 1)
        // A user scroll genuinely cancels the remaining repin and clears the handle.
        h.controller.perform(.reading)
        await h.clock.settle()
        #expect(!h.controller.isRepinning)
        #expect(h.clock.pendingSleepers == 0)
    }

    @Test("Supersession: automatic intents yield to placements; user intents cancel everything")
    func supersession() async {
        let h = Harness()
        await h.mountSettled()
        h.adapter.onScreen = ["m5"]
        h.adapter.aligned = ["m5"]
        h.controller.perform(.restoreAnchor(messageId: "m5"))
        h.adapter.commands.removeAll()

        // Automatic work never interrupts a placement that is still landing.
        h.adapter.showBlank()
        h.controller.perform(.recoverStranded)
        h.controller.perform(.repinAfterMeasurement)
        h.controller.perform(.keyboardShown)
        #expect(h.adapter.commands.isEmpty)
        #expect(h.controller.isRestoringAnchor)

        // A user jump to the bottom takes over and the restore never pulls the list back up.
        h.adapter.showBottom(tailId: h.tailId)
        h.controller.perform(.followBottom)
        #expect(!h.controller.isRestoringAnchor)
        await h.clock.run(for: .seconds(3))
        #expect(!h.adapter.commands.contains(.row("m5", .top, animated: false)))
        #expect(h.controller.followLatch.isFollowing)

        // A placement cancels a pending keyboard follow.
        h.controller.handle(.keyboardChanged(isActive: true))
        h.controller.perform(.prependOlder(anchorId: "m2"))
        h.adapter.commands.removeAll()
        await h.clock.run(for: .milliseconds(300))
        #expect(!h.adapter.commands.contains(.bottom(animated: true)))
    }

    @Test("A session mount resets measurements and never rebuilds the surface")
    func mountIsNotARebuild() async {
        let h = Harness()
        await h.mountSettled()
        #expect(h.adapter.resetCount == 1)
        #expect(h.controller.rebuildCount == 0)
        h.controller.handle(.mount(sessionKey: "ws:test#agent:b"))
        #expect(h.remembered.contains { $0.1 == h.sessionKey })
        #expect(h.adapter.resetCount == 2)
        #expect(h.controller.rebuildCount == 0)
    }

    @Test("Stream deltas while reading mark unseen content once, not once per batch")
    func streamDeltasWhileReadingNotifyOnce() async {
        let h = Harness()
        await h.mountSettled()
        h.adapter.distanceFromBottom = 400
        h.controller.handle(.scrollPhaseChanged(old: .idle, new: .interacting))
        h.controller.handle(.bucketChanged(.init(isWithinReArm: false, isFarFromBottom: true, isStranded: false)))
        h.controller.handle(.scrollPhaseChanged(old: .interacting, new: .idle))
        h.streaming = true
        h.controller.handle(.streamDeltaArrived)
        #expect(h.controller.hasUnseenBottomContent)
        let notified = ObservationFlag()
        withObservationTracking { _ = h.controller.hasUnseenBottomContent } onChange: { notified.set() }
        for _ in 0..<5 { h.controller.handle(.streamDeltaArrived) }
        #expect(!notified.value)
    }

    @Test("New messages while reading count as unread instead of moving the list")
    func messagesWhileReadingCountUnread() async {
        let h = Harness()
        await h.mountSettled()
        h.adapter.distanceFromBottom = 400
        h.adapter.onScreen = []
        h.controller.handle(.scrollPhaseChanged(old: .idle, new: .interacting))
        h.controller.handle(.bucketChanged(.init(isWithinReArm: false, isFarFromBottom: true, isStranded: false)))
        h.controller.handle(.scrollPhaseChanged(old: .interacting, new: .idle))
        #expect(!h.controller.followLatch.isFollowing)
        let old = h.tailId
        h.messages.append(contentsOf: [Harness.message("n1"), Harness.message("n2")])
        h.controller.handle(.messagesArrived(oldTailId: old, newTailId: "n2"))
        #expect(h.controller.unseenCount == 2)
        #expect(h.controller.hasUnseenBottomContent)
        #expect(!h.adapter.commands.contains(.bottom(animated: true)))
    }

    @Test("Steer reshapes the tail while following: the list lands on the newest row again")
    func steerReshapeWhileFollowingSettlesAtBottom() async {
        let h = Harness()
        await h.mountSettled()
        #expect(h.controller.followLatch.isFollowing)
        // The steered follow-up shows up between existing rows; the viewport went blank.
        h.messages.insert(Harness.message("steer"), at: h.messages.count - 1)
        h.adapter.showBlank()
        h.controller.handle(.timelineReshaped)
        #expect(h.adapter.commands.first == .bottom(animated: false))
        await h.clock.run(for: .seconds(2))
        #expect(h.adapter.commands.contains(.row(h.tailId, .bottom, animated: false)))
        #expect(h.controller.followLatch.isFollowing)
    }

    @Test("Steer reshapes the tail while reading history: the reader's position is left alone")
    func steerReshapeWhileReadingKeepsPosition() async {
        let h = Harness()
        await h.mountSettled()
        h.adapter.distanceFromBottom = 400
        h.adapter.onScreen = []
        h.controller.handle(.scrollPhaseChanged(old: .idle, new: .interacting))
        h.controller.handle(.bucketChanged(.init(isWithinReArm: false, isFarFromBottom: true, isStranded: false)))
        h.controller.handle(.scrollPhaseChanged(old: .interacting, new: .idle))
        h.adapter.commands.removeAll()
        h.messages.insert(Harness.message("steer"), at: h.messages.count - 1)
        h.controller.handle(.timelineReshaped)
        await h.clock.run(for: .seconds(1))
        #expect(h.adapter.commands.isEmpty)
        #expect(!h.controller.followLatch.isFollowing)
    }
}

@MainActor
@Test("SwiftUI adapter rebuild remounts the surface: token bumps, proxy and measurements drop")
func swiftUIAdapterRebuildRemountsSurface() {
    let adapter = SwiftUIChatViewportAdapter()
    let before = adapter.surfaceToken
    adapter.rebuildSurface()
    #expect(adapter.surfaceToken == before + 1)
    #expect(adapter.proxy == nil)
    #expect(adapter.hasVisibleRows == false)
    adapter.rebuildSurface()
    #expect(adapter.surfaceToken == before + 2)
}

@MainActor
@Suite("ChatScrollController remounting engine")
struct ChatScrollRemountTests {
    private func remounting(_ h: Harness) {
        h.adapter.onRemount = { [unowned h] in h.controller.handle(.mount(sessionKey: h.sessionKey)) }
    }

    @Test("A remount that stays blank keeps the follower's rebuild budget and stops at the cap")
    func followerRemountLoopIsBounded() async {
        let h = Harness()
        await h.mountSettled()
        remounting(h)
        h.controller.handle(.sceneEnteredBackground)
        h.adapter.showBlank()
        h.controller.handle(.sceneBecameActive)
        await h.clock.run(for: .seconds(30))
        let cap = HCChatSurfaceRecoveryArbitrator().maxConsecutiveRebuilds
        #expect(h.controller.rebuildCount >= 1)
        #expect(h.controller.rebuildCount <= cap)
        #expect(h.controller.pendingRecoveryRemount == nil)
        let rebuildsSoFar = h.controller.rebuildCount
        await h.clock.run(for: .seconds(30))
        #expect(h.controller.rebuildCount == rebuildsSoFar)
    }

    @Test("A remount for a reader lands on the remembered row, bounded, never forced to the bottom")
    func readerRemountLoopIsBounded() async {
        let h = Harness()
        await h.mountSettled()
        remounting(h)
        h.placementTarget = .anchor(messageId: "m5")
        h.controller.perform(.reading)
        h.adapter.showBlank()
        h.controller.perform(.foregroundRecover(followingBottom: false))
        await h.clock.run(for: .seconds(30))
        let cap = HCChatSurfaceRecoveryArbitrator().maxConsecutiveRebuilds
        #expect((1...cap).contains(h.controller.rebuildCount))
        #expect(h.adapter.commands.contains(.row("m5", .top, animated: false)))
        let rebuildsSoFar = h.controller.rebuildCount
        await h.clock.run(for: .seconds(30))
        #expect(h.controller.rebuildCount == rebuildsSoFar)
    }

    @Test("A follower's remount lands at the bottom even when the session would restore a row")
    func followerRemountLandsAtBottom() async {
        let h = Harness()
        await h.mountSettled()
        remounting(h)
        h.placementTarget = .anchor(messageId: "m5")
        h.adapter.commands.removeAll()
        h.controller.rebuild(reanchor: false)
        #expect(h.controller.pendingRecoveryRemount == .bottom)
        h.adapter.showBottom(tailId: h.tailId)
        await h.clock.run(for: .seconds(2))
        #expect(h.controller.pendingRecoveryRemount == nil)
        #expect(!h.adapter.commands.contains(.row("m5", .top, animated: false)))
        #expect(h.adapter.commands.contains(.bottom(animated: false)))
    }
}

@MainActor
@Suite("ChatScrollController older-page landing")
struct ChatScrollPaginationTests {
    private func readingHarness() async -> Harness {
        let h = Harness()
        await h.mountSettled()
        h.controller.perform(.reading)
        h.adapter.commands.removeAll()
        return h
    }

    @Test("A page that lands untouched pins the reader's row")
    func paginationPinsRow() async {
        let h = await readingHarness()
        let ticket = h.controller.beginPagination()
        h.messages.insert(Harness.message("older"), at: 0)
        h.controller.finishPagination(ticket, anchorId: "m3")
        #expect(h.adapter.commands == [.row("m3", .top, animated: false)])
    }

    @Test("followBottom during the page load drops the stale prepend")
    func paginationDroppedAfterFollowBottom() async {
        let h = await readingHarness()
        let ticket = h.controller.beginPagination()
        h.controller.perform(.followBottom)
        h.adapter.showBottom(tailId: h.tailId)
        h.messages.insert(Harness.message("older"), at: 0)
        h.controller.finishPagination(ticket, anchorId: "m3")
        await h.clock.run(for: .seconds(3))
        #expect(!h.adapter.commands.contains(.row("m3", .top, animated: false)))
        #expect(h.controller.followLatch.isFollowing)
    }

    @Test("A session switch during the page load drops the stale prepend and keeps the new placement")
    func paginationDroppedAfterSessionSwitch() async {
        let h = await readingHarness()
        let ticket = h.controller.beginPagination()
        h.controller.handle(.mount(sessionKey: "ws:test#agent:other"))
        let epochAfterMount = h.controller.intentEpoch
        h.controller.finishPagination(ticket, anchorId: "m3")
        #expect(!h.adapter.commands.contains(.row("m3", .top, animated: false)))
        #expect(h.controller.intentEpoch == epochAfterMount)
    }

    @Test("ChatFeatureView.syncReduceMotion updates both SwiftUIChatViewportAdapter and ChatScrollController live mid-session")
    func liveReduceMotionSyncSwitchesViewportExecutionBranchWithoutSurfaceRebuild() {
        let viewport = SwiftUIChatViewportAdapter()
        let controller = ChatScrollController()
        var bodyInvocations = 0

        // Initial bind with Reduce Motion disabled -> animated scroll uses HCMotion.smooth spring.
        ChatFeatureView.syncReduceMotion(false, viewport: viewport, scroll: controller)
        #expect(!viewport.reduceMotion())
        #expect(!controller.environment.reduceMotion())
        #expect(viewport.surfaceToken == 0)
        #expect(
            viewport.executeWithMotionPolicy(animated: true) { bodyInvocations += 1 }
                == .animatedSmoothSpring
        )
        #expect(bodyInvocations == 1)

        // Mid-session Reduce Motion toggle ON (without rebuilding scroll surface) -> reduced branch.
        ChatFeatureView.syncReduceMotion(true, viewport: viewport, scroll: controller)
        #expect(viewport.reduceMotion())
        #expect(controller.environment.reduceMotion())
        #expect(viewport.surfaceToken == 0)
        #expect(
            viewport.executeWithMotionPolicy(animated: true) { bodyInvocations += 1 }
                == .transactionAnimationsDisabled
        )
        #expect(bodyInvocations == 2)

        // Mid-session Reduce Motion toggle OFF -> restores smooth spring for animated scrolls while keeping non-animated disabled.
        ChatFeatureView.syncReduceMotion(false, viewport: viewport, scroll: controller)
        #expect(!viewport.reduceMotion())
        #expect(!controller.environment.reduceMotion())
        #expect(
            viewport.executeWithMotionPolicy(animated: true) { bodyInvocations += 1 }
                == .animatedSmoothSpring
        )
        #expect(
            viewport.executeWithMotionPolicy(animated: false) { bodyInvocations += 1 }
                == .transactionAnimationsDisabled
        )
        #expect(bodyInvocations == 4)
    }
}
