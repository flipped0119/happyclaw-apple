import HappyClawFeatureSupport
#if DEBUG
import CoreGraphics
import Foundation
import HappyClawChatUI
import HappyClawCore
@testable import HappyClawFeatures
import HappyClawKit
import SwiftUI
import Testing

private final class PersistentScrollCredentialStore: CredentialStoring, @unchecked Sendable {
    private let credentials = ServerCredentials(
        serverURL: "https://scroll-restore.example.com",
        username: "reader",
        sessionToken: "tok.scroll"
    )
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { credentials }
    func clear() {}
}

private final class ScrollLockStateStore: AppLockStateStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var state: HCAppLockState?
    init(_ state: HCAppLockState?) { self.state = state }
    func load() -> HCAppLockState? { lock.withLock { state } }
    func save(_ state: HCAppLockState) throws { lock.withLock { self.state = state } }
    func clear() { lock.withLock { state = nil } }
}

@MainActor
private final class ScrollRestoreViewportFake: ChatListViewportAdapter {
    enum Command: Equatable {
        case bottom(animated: Bool)
        case row(String, ChatScrollAnchor, animated: Bool)
        case rebuild
    }

    var commands: [Command] = []
    var distanceFromBottom: CGFloat? = 0
    var measuredContentHeight: Int? = 8_000
    var viewportOverlapsContent: Bool? = true
    var hasVisibleRows = true
    var onScreen: Set<String> = []
    var aligned: Set<String> = []
    var topVisible: String?
    var resetCount = 0
    var onRemount: (() -> Void)?

    func scrollToBottom(animated: Bool) {
        commands.append(.bottom(animated: animated))
    }

    func scrollTo(_ messageId: String, anchor: ChatScrollAnchor, animated: Bool) {
        commands.append(.row(messageId, anchor, animated: animated))
    }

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

    func parkAtBottom(tailId: String) {
        distanceFromBottom = 0
        viewportOverlapsContent = true
        hasVisibleRows = true
        onScreen = [tailId]
        aligned = []
        topVisible = tailId
    }

    func parkInOlderHistory(anchorId: String, visibleIds: Set<String>? = nil) {
        distanceFromBottom = 1_800
        viewportOverlapsContent = true
        hasVisibleRows = true
        onScreen = visibleIds ?? [anchorId]
        aligned = [anchorId]
        topVisible = anchorId
    }

    func simulateBlankViewport() {
        distanceFromBottom = nil
        viewportOverlapsContent = false
        hasVisibleRows = false
        onScreen = []
        aligned = []
    }
}

/// Real `AppStore` + `SceneSession` + `ChatScrollController` rig sharing `UserDefaults`,
/// matching `ChatFeatureView.bindScrollEnvironment()` without launching an XCUITest process.
@MainActor
private final class ScrollRestoreRig {
    static let workspaceJid = "web:default"
    static let mainSessionId = "main"
    static let secondSessionId = "ops-review"
    static let mainSessionKey = "web:default#agent:main"
    static let secondSessionKey = "web:default#agent:ops-review"

    let defaults: UserDefaults
    let clock: ManualTestClock
    let cacheDirectory: URL
    let environment: AppEnvironment
    let store: AppStore
    let scene: SceneSession
    let viewport = ScrollRestoreViewportFake()
    let controller: ChatScrollController

    init(defaults: UserDefaults, clock: ManualTestClock = ManualTestClock(), messageCount: Int = 36) {
        self.defaults = defaults
        self.clock = clock
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let cacheDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-scroll-restore-\(UUID().uuidString)", isDirectory: true)
        self.cacheDirectory = cacheDirectory
        let environment = AppEnvironment(
            keychain: PersistentScrollCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: URLSession(configuration: .ephemeral),
            stateCacheDirectory: cacheDirectory,
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        self.environment = environment
        let scene = environment.makeSceneSession()
        let store = scene.store
        store.connectionState = .connected(demo: false)
        store.workspaces = [
            WorkspaceGroup(jid: Self.workspaceJid, name: "HappyClaw Home", folder: "main", isHome: true),
        ]
        store.sessionsByWorkspace = [
            Self.workspaceJid: [
                SessionInfo(id: Self.mainSessionId, name: "长会话阅读测试", createdAt: "2026-12-09T00:00:00Z"),
                SessionInfo(id: Self.secondSessionId, name: "第二会话", createdAt: "2026-12-09T00:05:00Z"),
            ],
        ]
        store.messagesBySessionKey[Self.mainSessionKey] = (1...messageCount).map {
            Self.makeMessage(index: $0, chatJid: Self.mainSessionKey)
        }
        store.messagesBySessionKey[Self.secondSessionKey] = (1...8).map {
            Self.makeMessage(index: $0, chatJid: Self.secondSessionKey, prefix: "s2")
        }
        store.selectedWorkspaceJid = Self.workspaceJid
        store.selectedSessionId = Self.mainSessionId
        self.store = store

        scene.selectedWorkspaceJid = Self.workspaceJid
        scene.selectedSessionId = Self.mainSessionId
        self.scene = scene

        let controller = ChatScrollController(clock: clock)
        controller.attach(viewport)
        controller.environment = ChatScrollEnvironment(
            messages: { [unowned scene] in scene.activeMessages },
            activeSessionKey: { [unowned scene] in scene.activeSessionKey },
            hasTrailingNonMessageContent: { [unowned scene, unowned store] in
                scene.activeReducer.shouldDisplayLiveTurn || store.chatError != nil
            },
            isStreaming: { [unowned scene] in scene.activeReducer.isStreaming },
            initialPlacement: { [unowned store] in store.initialScrollPlacement(for: $0) },
            rememberAnchor: { [unowned store] id, key in store.rememberReadAnchor(id, for: key) },
            messagesForSession: { [unowned store] in store.messagesBySessionKey[$0] ?? [] },
            reduceMotion: { false }
        )
        self.controller = controller
    }

    deinit {
        try? FileManager.default.removeItem(at: cacheDirectory)
    }

    var tailId: String { scene.activeMessages.last!.id }

    static func makeMessage(index: Int, chatJid: String, prefix: String = "m") -> ChatMessage {
        ChatMessage(
            id: "\(prefix)-\(index)",
            chatJid: chatJid,
            sender: index.isMultiple(of: 2) ? "assistant" : "user",
            senderName: index.isMultiple(of: 2) ? "HappyClaw" : "User",
            content: "[MSG #\(index)] scroll restore test payload",
            timestamp: String(format: "2026-12-09T00:00:%02dZ", index % 60),
            isFromMe: !index.isMultiple(of: 2)
        )
    }

    /// Mounts the currently selected session and advances the clock until placement settles.
    func mountActiveSessionAndSettle(prepareViewport: (ScrollRestoreViewportFake) -> Void) async {
        prepareViewport(viewport)
        controller.handle(.sceneBecameActive)
        controller.handle(.mount(sessionKey: scene.activeSessionKey))
        await clock.run(for: .seconds(2))
    }

    /// Simulates a user dragging up to `anchorId` in older history and releasing their finger.
    func userScrollsUpToHistory(anchorId: String) {
        controller.handle(.scrollPhaseChanged(old: .idle, new: .interacting))
        viewport.parkInOlderHistory(anchorId: anchorId, visibleIds: [anchorId, "m-9", "m-10"])
        controller.handle(
            .bucketChanged(.init(isWithinReArm: false, isFarFromBottom: true, isStranded: false))
        )
        controller.handle(.scrollPhaseChanged(old: .interacting, new: .idle))
    }
}

/// State-machine tests migrated from `HappyClawScrollRestoreUITests` and
/// `HappyClawAppLockUITests.testReaderInOlderHistoryKeepsVisibleMessagesAfterUnlock` (#191).
@Suite("Chat scroll anchor restoration & App Lock history state machine", .serialized)
@MainActor
struct ChatScrollRestoreStateTests {
    private func makeDefaults() throws -> (UserDefaults, String) {
        let suite = "io.happyclaw.scroll-restore-state.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        return (defaults, suite)
    }

    @Test("A remembered anchor on a queued or steer message that the timeline now hides opens at the bottom, not blank")
    func anchorOnHiddenFollowUpFallsBackToBottom() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let rig = ScrollRestoreRig(defaults: defaults)
        let key = ScrollRestoreRig.mainSessionKey
        // The reader stopped on a queued message while it was still a visible row...
        rig.store.rememberReadAnchor("follow-1", for: key)
        // ...then its receipt arrived as a hidden follow-up with the same id.
        rig.store.messagesBySessionKey[key]?.append(ChatMessage(
            id: "follow-1", chatJid: key, sender: "user", senderName: "User",
            content: "排队中的消息", timestamp: "2026-12-09T00:00:59Z",
            isFromMe: false, deliveryStatus: "queued", deliveryMode: "steer"
        ))
        #expect(!rig.scene.activeMessages.contains { $0.id == "follow-1" })
        #expect(rig.store.initialScrollPlacement(for: key) == .bottom)

        // Once the follow-up is released into the transcript the anchor is honoured again.
        if let i = rig.store.messagesBySessionKey[key]?.firstIndex(where: { $0.id == "follow-1" }) {
            rig.store.messagesBySessionKey[key]?[i].deliveryStatus = "released"
        }
        #expect(rig.store.initialScrollPlacement(for: key) == .anchor(messageId: "follow-1"))
    }

    @Test("1. Switching sessions after reading older history restores the top visible anchor and shows jump-to-bottom")
    func switchingSessionsRestoresHistoryAnchorAndShowsJumpButton() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let rig = ScrollRestoreRig(defaults: defaults)
        #expect(rig.store.persistsReadAnchors)
        await rig.mountActiveSessionAndSettle { $0.parkAtBottom(tailId: "m-36") }
        #expect(rig.controller.followLatch.isFollowing)
        #expect(!rig.controller.showsJumpToBottom)

        // User scrolls up to m-8 and lets go -> anchor is persisted immediately.
        rig.userScrollsUpToHistory(anchorId: "m-8")
        #expect(!rig.controller.followLatch.isFollowing)
        #expect(rig.controller.showsJumpToBottom)
        #expect(rig.store.initialScrollPlacement(for: ScrollRestoreRig.mainSessionKey) == .anchor(messageId: "m-8"))

        // Switch to second session (which has no saved anchor -> lands at bottom).
        rig.controller.handle(.sessionWillChange(oldKey: ScrollRestoreRig.mainSessionKey))
        rig.scene.selectedSessionId = ScrollRestoreRig.secondSessionId
        rig.viewport.commands.removeAll()
        rig.viewport.parkAtBottom(tailId: "s2-8")
        rig.controller.handle(.mount(sessionKey: ScrollRestoreRig.secondSessionKey))
        await rig.clock.run(for: .seconds(1))
        #expect(rig.viewport.commands.contains(.bottom(animated: false)))
        #expect(rig.controller.followLatch.isFollowing)

        // Return to main session -> lands directly on m-8 (.top, unanimated), not bottom, with jump-to-bottom shown.
        rig.controller.handle(.sessionWillChange(oldKey: ScrollRestoreRig.secondSessionKey))
        rig.scene.selectedSessionId = ScrollRestoreRig.mainSessionId
        rig.viewport.commands.removeAll()
        rig.viewport.parkInOlderHistory(anchorId: "m-8", visibleIds: ["m-8", "m-9"])
        rig.controller.handle(.mount(sessionKey: ScrollRestoreRig.mainSessionKey))
        await rig.clock.run(for: .seconds(2))
        rig.controller.handle(
            .bucketChanged(.init(isWithinReArm: false, isFarFromBottom: true, isStranded: false))
        )

        #expect(!rig.viewport.commands.isEmpty)
        #expect(rig.viewport.commands.allSatisfy { $0 == .row("m-8", .top, animated: false) })
        #expect(!rig.controller.followLatch.isFollowing)
        #expect(rig.controller.showsJumpToBottom)
    }

    @Test("2. Two consecutive background/foreground trips while reading older history preserve position without drift")
    func twoBackgroundTripsKeepOlderHistoryPositionWithoutDrift() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let rig = ScrollRestoreRig(defaults: defaults)
        await rig.mountActiveSessionAndSettle { $0.parkAtBottom(tailId: "m-36") }
        rig.userScrollsUpToHistory(anchorId: "m-8")
        rig.viewport.commands.removeAll()

        // Two background -> foreground cycles with visible rows: zero scroll commands, zero rebuilds, zero drift.
        for _ in 1...2 {
            rig.controller.handle(.sceneEnteredBackground)
            #expect(rig.store.lastReadAnchorBySessionKey[ScrollRestoreRig.mainSessionKey]?.messageId == "m-8")
            rig.controller.handle(.sceneBecameActive)
            await rig.clock.run(for: .seconds(1))
            #expect(rig.viewport.commands.isEmpty)
            #expect(rig.controller.rebuildCount == 0)
            #expect(!rig.controller.followLatch.isFollowing)
            #expect(rig.controller.showsJumpToBottom)
        }

        // If UIKit/SwiftUI ever returns from background with a blank viewport, recovery rebuilds once and re-anchors to m-8 (never bottom).
        rig.controller.handle(.sceneEnteredBackground)
        rig.viewport.simulateBlankViewport()
        rig.controller.handle(.sceneBecameActive)
        let verifyWindowMs = HCChatScrollPolicy.foregroundVerifyMaxAttempts * HCChatScrollPolicy.foregroundVerifyIntervalMs + 250
        await rig.clock.run(for: .milliseconds(verifyWindowMs))
        #expect(rig.controller.rebuildCount == 1)
        #expect(rig.viewport.commands.first == .rebuild)
        #expect(rig.viewport.commands.contains(.row("m-8", .top, animated: false)))
        #expect(!rig.viewport.commands.contains(.bottom(animated: false)))
    }

    @Test("3. Cold relaunch loads persisted UserDefaults anchor and restores the exact historical row")
    func coldRelaunchRestoresPersistedAnchorFromUserDefaults() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        do {
            let firstLaunch = ScrollRestoreRig(defaults: defaults)
            await firstLaunch.mountActiveSessionAndSettle { $0.parkAtBottom(tailId: "m-36") }
            firstLaunch.userScrollsUpToHistory(anchorId: "m-8")
            firstLaunch.controller.handle(.sceneEnteredBackground)
            #expect(defaults.data(forKey: firstLaunch.store.readAnchorsDefaultsKey) != nil)
        }

        // Brand-new AppStore + SceneSession + ChatScrollController sharing only UserDefaults.
        let coldLaunch = ScrollRestoreRig(defaults: defaults)
        #expect(coldLaunch.store.lastReadAnchorBySessionKey[ScrollRestoreRig.mainSessionKey]?.messageId == "m-8")
        #expect(coldLaunch.store.initialScrollPlacement(for: ScrollRestoreRig.mainSessionKey) == .anchor(messageId: "m-8"))

        await coldLaunch.mountActiveSessionAndSettle {
            $0.parkInOlderHistory(anchorId: "m-8", visibleIds: ["m-8", "m-9"])
        }
        coldLaunch.controller.handle(
            .bucketChanged(.init(isWithinReArm: false, isFarFromBottom: true, isStranded: false))
        )
        #expect(!coldLaunch.viewport.commands.isEmpty)
        #expect(coldLaunch.viewport.commands.allSatisfy { $0 == .row("m-8", .top, animated: false) })
        #expect(!coldLaunch.controller.followLatch.isFollowing)
        #expect(coldLaunch.controller.showsJumpToBottom)
    }

    @Test("4. Staying at bottom records nil anchor, lands on newest message across resume, and keeps jump button hidden >4s")
    func stayingAtBottomKeepsNilAnchorAndJumpButtonHiddenAcrossResume() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let rig = ScrollRestoreRig(defaults: defaults)
        await rig.mountActiveSessionAndSettle { $0.parkAtBottom(tailId: "m-36") }
        #expect(rig.store.lastReadAnchorBySessionKey[ScrollRestoreRig.mainSessionKey] == nil)
        #expect(rig.store.initialScrollPlacement(for: ScrollRestoreRig.mainSessionKey) == .bottom)
        #expect(!rig.controller.showsJumpToBottom)

        rig.viewport.commands.removeAll()
        rig.controller.handle(.sceneEnteredBackground)
        #expect(rig.store.lastReadAnchorBySessionKey[ScrollRestoreRig.mainSessionKey] == nil)

        rig.controller.handle(.sceneBecameActive)
        #expect(rig.viewport.commands.first == .bottom(animated: false))

        // Sample continuously across a 4.5s post-settle window: jump-to-bottom never flickers on.
        for _ in 0..<9 {
            await rig.clock.run(for: .milliseconds(500))
            #expect(rig.controller.followLatch.isFollowing)
            #expect(!rig.controller.showsJumpToBottom)
        }
        #expect(rig.controller.rebuildCount == 0)
    }

    @Test("5. Jumping to bottom while anchor restore is mid-flight cancels remaining retries so it never snaps back")
    func jumpToBottomMidRestoreCancelsAnchorRetries() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let rig = ScrollRestoreRig(defaults: defaults)
        rig.store.rememberReadAnchor("m-8", for: ScrollRestoreRig.mainSessionKey)

        // Mount into older history, where anchor restore is still mid-flight waiting on verification ticks.
        rig.viewport.parkInOlderHistory(anchorId: "m-8", visibleIds: ["m-8"])
        rig.viewport.aligned = [] // keep tracker retrying until cancelled
        rig.controller.handle(.sceneBecameActive)
        rig.controller.handle(.mount(sessionKey: ScrollRestoreRig.mainSessionKey))
        await rig.clock.advance(by: .milliseconds(40))
        #expect(rig.controller.isRestoringAnchor)

        // User taps `chat-jump-to-bottom` (`perform(.followBottom)`) while `.restoreAnchor` is still running.
        rig.viewport.commands.removeAll()
        rig.viewport.parkAtBottom(tailId: "m-36")
        rig.controller.perform(.followBottom)
        rig.controller.handle(
            .bucketChanged(.init(isWithinReArm: true, isFarFromBottom: false, isStranded: false))
        )
        #expect(!rig.controller.isRestoringAnchor)
        #expect(rig.controller.followLatch.isFollowing)
        #expect(!rig.controller.showsJumpToBottom)
        #expect(rig.viewport.commands.first == .bottom(animated: true))

        // Run the clock for 20 full seconds (covering any stretched retry window): zero late `.row("m-8", ...)` retries.
        await rig.clock.run(for: .seconds(20))
        let lateAnchorCommands = rig.viewport.commands.filter {
            if case .row("m-8", _, _) = $0 { return true }
            return false
        }
        #expect(lateAnchorCommands.isEmpty)
        #expect(rig.controller.followLatch.isFollowing)
        #expect(!rig.controller.showsJumpToBottom)

        // Verify `handle(.userRequestedBottom)` (e.g. user sends a message mid-restore) cancels anchor retries too.
        rig.store.rememberReadAnchor("m-8", for: ScrollRestoreRig.mainSessionKey)
        rig.viewport.parkInOlderHistory(anchorId: "m-8", visibleIds: ["m-8"])
        rig.viewport.aligned = []
        rig.controller.handle(.mount(sessionKey: ScrollRestoreRig.mainSessionKey))
        await rig.clock.advance(by: .milliseconds(40))
        #expect(rig.controller.isRestoringAnchor)

        rig.viewport.commands.removeAll()
        rig.viewport.parkAtBottom(tailId: "m-36")
        rig.controller.handle(.userRequestedBottom)
        await rig.clock.run(for: .seconds(5))
        #expect(!rig.viewport.commands.contains {
            if case .row("m-8", _, _) = $0 { return true }
            return false
        })
        #expect(rig.store.lastReadAnchorBySessionKey[ScrollRestoreRig.mainSessionKey] == nil)
    }

    @Test("6. Jumping to bottom clears persisted anchor across session switches and cold relaunches")
    func jumpToBottomClearsPersistedAnchorAcrossReopenAndColdRelaunch() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let rig = ScrollRestoreRig(defaults: defaults)
        await rig.mountActiveSessionAndSettle { $0.parkAtBottom(tailId: "m-36") }

        // Persist a history anchor first.
        rig.userScrollsUpToHistory(anchorId: "m-8")
        rig.controller.handle(.sceneEnteredBackground)
        #expect(rig.store.lastReadAnchorBySessionKey[ScrollRestoreRig.mainSessionKey]?.messageId == "m-8")

        // Resume, tap jump-to-bottom, and settle at bottom -> clears anchor in memory and UserDefaults.
        rig.controller.handle(.sceneBecameActive)
        rig.viewport.parkAtBottom(tailId: "m-36")
        rig.controller.perform(.followBottom)
        rig.controller.handle(
            .bucketChanged(.init(isWithinReArm: true, isFarFromBottom: false, isStranded: false))
        )
        await rig.clock.run(for: .seconds(1))
        #expect(rig.store.lastReadAnchorBySessionKey[ScrollRestoreRig.mainSessionKey] == nil)
        #expect(rig.store.initialScrollPlacement(for: ScrollRestoreRig.mainSessionKey) == .bottom)

        // Leaving the session and coming back lands at .bottom, not m-8.
        rig.controller.handle(.disappeared)
        rig.viewport.commands.removeAll()
        rig.controller.handle(.mount(sessionKey: ScrollRestoreRig.mainSessionKey))
        await rig.clock.run(for: .seconds(1))
        #expect(rig.viewport.commands.first == .bottom(animated: false))
        #expect(!rig.viewport.commands.contains(.row("m-8", .top, animated: false)))
        #expect(rig.controller.followLatch.isFollowing)
        #expect(!rig.controller.showsJumpToBottom)

        // Cold-launching a brand-new AppStore from the same UserDefaults also lands at .bottom.
        let relaunched = ScrollRestoreRig(defaults: defaults)
        #expect(relaunched.store.lastReadAnchorBySessionKey[ScrollRestoreRig.mainSessionKey] == nil)
        #expect(relaunched.store.initialScrollPlacement(for: ScrollRestoreRig.mainSessionKey) == .bottom)
    }

    @Test("7. App Lock background/foreground unlock while reading older history defers recovery until unlock and keeps position")
    func appLockUnlockInOlderHistoryDefersRecoveryAndPreservesPosition() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let lockStore = ScrollLockStateStore(HCAppLockState(enabled: true, delaySeconds: 0, lastActiveAt: nil))
        let appLock = AppLockCoordinator(
            userDefaults: defaults,
            lockStateStore: lockStore,
            authenticator: { _ in .succeeded }
        )
        // Initial unlock after launch, with one active scene registered.
        let lockScene = UUID()
        await appLock.unlock()
        appLock.sceneDidChangePhase(lockScene, to: .active)
        #expect(!appLock.isLocked)

        let rig = ScrollRestoreRig(defaults: defaults)
        await rig.mountActiveSessionAndSettle { $0.parkAtBottom(tailId: "m-36") }
        rig.userScrollsUpToHistory(anchorId: "m-8")
        rig.viewport.commands.removeAll()

        // Background locks the app immediately (delaySeconds == 0).
        appLock.sceneDidChangePhase(lockScene, to: .background)
        #expect(appLock.isLocked)
        rig.controller.handle(.lockChanged(isLocked: appLock.isLocked))
        rig.controller.handle(.sceneEnteredBackground)
        #expect(rig.store.lastReadAnchorBySessionKey[ScrollRestoreRig.mainSessionKey]?.messageId == "m-8")

        // Scene becomes active while still locked: HCChatForegroundGate defers recovery until unlock.
        appLock.sceneDidChangePhase(lockScene, to: .active)
        #expect(appLock.isLocked)
        rig.viewport.simulateBlankViewport()
        rig.controller.handle(.sceneBecameActive)
        #expect(!rig.controller.isVerifyingForeground)
        #expect(rig.viewport.commands.isEmpty)

        // Now user authenticates -> unlock releases the gate, verifies the viewport, and re-anchors to m-8 (never bottom).
        await appLock.unlock()
        #expect(!appLock.isLocked)
        rig.controller.handle(.lockChanged(isLocked: appLock.isLocked))
        #expect(rig.controller.isVerifyingForeground)

        let verifyWindowMs = HCChatScrollPolicy.foregroundVerifyMaxAttempts * HCChatScrollPolicy.foregroundVerifyIntervalMs + 250
        await rig.clock.run(for: .milliseconds(verifyWindowMs))
        #expect(rig.controller.rebuildCount == 1)
        #expect(rig.viewport.commands.first == .rebuild)
        #expect(rig.viewport.commands.contains(.row("m-8", .top, animated: false)))
        #expect(!rig.viewport.commands.contains(.bottom(animated: false)))
        #expect(!rig.controller.followLatch.isFollowing)
        #expect(rig.controller.showsJumpToBottom)
    }
}
#endif
