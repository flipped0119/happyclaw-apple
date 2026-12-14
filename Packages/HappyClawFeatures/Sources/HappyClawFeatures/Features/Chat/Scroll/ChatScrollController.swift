import CoreGraphics
import Foundation
import HappyClawCore
import HappyClawKit
import Observation

/// What the controller needs to know about the conversation, read when it is needed.
@MainActor
struct ChatScrollEnvironment {
    var messages: () -> [ChatMessage]
    var activeSessionKey: () -> String?
    /// A live turn or an inline error sits below the last message.
    var hasTrailingNonMessageContent: () -> Bool
    var isStreaming: () -> Bool
    var initialPlacement: (_ sessionKey: String) -> HCChatScrollPolicy.InitialPlacement
    var rememberAnchor: (_ messageId: String?, _ sessionKey: String) -> Void
    var messagesForSession: (_ sessionKey: String) -> [ChatMessage]
    var reduceMotion: () -> Bool
    /// macOS trackpads coast to rest through an idle phase; iOS reports deceleration explicitly.
    var allowsIdleDeceleration = false

    static let inert = ChatScrollEnvironment(
        messages: { [] },
        activeSessionKey: { nil },
        hasTrailingNonMessageContent: { false },
        isStreaming: { false },
        initialPlacement: { _ in .bottom },
        rememberAnchor: { _, _ in },
        messagesForSession: { _ in [] },
        reduceMotion: { false }
    )
}

/// Owns every programmatic movement of the chat list.
///
/// The view forwards typed events (`handle(_:)`) and the jump button's request
/// (`perform(.followBottom)`); the controller turns them into scroll intents, runs each with a
/// clear supersession rule (see `ChatScrollIntent`), and verifies landings against the
/// adapter's measured geometry. All waiting goes through the injected clock, so tests drive
/// every retry loop with a manual clock instead of real time.
@MainActor
@Observable
final class ChatScrollController {
    // MARK: Rendered state

    private(set) var isNearBottom = true
    private(set) var isFarFromBottom = false
    private(set) var isWithinReArmOfBottom = true
    private(set) var followLatch = HCChatScrollPolicy.FollowLatch()
    private(set) var hasUnseenBottomContent = false
    private(set) var unseenCount = 0
    /// Bumped on every user jump to the bottom (drives the haptic in the view).
    private(set) var scrollActionCount = 0
    /// How many times the engine was asked to re-materialize a blank viewport.
    private(set) var rebuildCount = 0
    func noteRebuild() { rebuildCount += 1 }
    /// Bumped by every user or placement intent and every mount; stale page loads check it.
    var intentEpoch = 0
    /// How to land once a remounting engine reports its new surface for the same session.
    enum RecoveryRemount: Equatable { case bottom, anchor }
    var pendingRecoveryRemount: RecoveryRemount?
    /// Mirrors `placement.isSettlingToBottom` for the jump button.
    private(set) var isSettlingToBottom = false

    // MARK: Bookkeeping (never rendered)

    @ObservationIgnored let clock: any Clock<Duration>
    @ObservationIgnored weak var adapter: (any ChatListViewportAdapter)?
    @ObservationIgnored var environment: ChatScrollEnvironment = .inert
    @ObservationIgnored var placement = HCChatPlacementRuns() {
        didSet {
            let settling = placement.isSettlingToBottom
            if isSettlingToBottom != settling { isSettlingToBottom = settling }
        }
    }
    @ObservationIgnored private(set) var isProgrammaticJump = false
    @ObservationIgnored private(set) var hasSettledInitialScroll = false
    @ObservationIgnored var lastSeenTailId: String?
    @ObservationIgnored private(set) var isUserScrolling = false
    @ObservationIgnored var repinBudget = HCChatScrollPolicy.BottomRepinBudget()
    @ObservationIgnored var repinToken: UInt64 = 0
    @ObservationIgnored var repinTask: Task<Void, Never>?
    @ObservationIgnored var placementTask: Task<Void, Never>?
    @ObservationIgnored var jumpTask: Task<Void, Never>?
    @ObservationIgnored var keyboardTask: Task<Void, Never>?
    @ObservationIgnored var verifyTask: Task<Void, Never>?
    @ObservationIgnored private(set) var mountedSessionKey: String?
    @ObservationIgnored var arbitrator = HCChatSurfaceRecoveryArbitrator()
    @ObservationIgnored var gate = HCChatForegroundGate()

    init(clock: any Clock<Duration> = ContinuousClock()) {
        self.clock = clock
    }

    func attach(_ adapter: any ChatListViewportAdapter) {
        self.adapter = adapter
    }

    var isRestoringAnchor: Bool { placement.isRestoringAnchor }
    var isRepinning: Bool { repinTask != nil }
    var isVerifyingForeground: Bool { verifyTask != nil }
    var hasPendingPlacement: Bool { placementTask != nil }

    var showsJumpToBottom: Bool {
        HCChatScrollPolicy.shouldShowJumpToBottomButton(
            hasContent: !environment.messages().isEmpty || environment.hasTrailingNonMessageContent(),
            isWithinReArmOfBottom: isWithinReArmOfBottom,
            isFarFromBottom: isFarFromBottom,
            isFollowingBottom: followLatch.isFollowing,
            isSettlingToBottom: placement.isSettlingToBottom
        )
    }

    // MARK: - Intents

    func perform(_ intent: ChatScrollIntent) {
        if intent.kind != .automatic { intentEpoch &+= 1 }
        switch intent.kind {
        case .user:
            cancelAll()
        case .placement:
            if case .foregroundRecover = intent {
                cancelAll()
            } else {
                cancelPlacementWork(keepVerification: true)
            }
        case .automatic:
            guard !placement.isSettlingToBottom, !placement.isRestoringAnchor,
                  !isProgrammaticJump, verifyTask == nil, !isUserScrolling else { return }
        }
        switch intent {
        case .initial:
            applyInitialPlacement()
        case let .restoreAnchor(messageId):
            settleToRememberedAnchor(messageId)
        case .followBottom:
            jumpToBottomAndSettle()
        case .reading:
            followLatch = HCChatScrollPolicy.resolveFollow(current: followLatch, event: .userScrollBegin)
        case let .jump(messageId):
            jump(to: messageId, verifySearchMatch: false)
        case let .searchJump(messageId):
            jump(to: messageId, verifySearchMatch: true)
        case let .prependOlder(anchorId):
            adapter?.scrollTo(anchorId, anchor: .top, animated: false)
            repinAfterPrepend(anchorId)
        case .keyboardShown:
            guard isNearBottom else { return }
            keyboardTask?.cancel()
            keyboardTask = Task { @MainActor [weak self] in
                try? await self?.clock.sleep(for: .milliseconds(Self.keyboardFollowDelayMs))
                guard let self, !Task.isCancelled, self.isNearBottom, !self.isUserScrolling else { return }
                self.adapter?.scrollToBottom(animated: !self.environment.reduceMotion())
            }
        case let .foregroundRecover(followingBottom):
            guard !environment.messages().isEmpty else { return }
            if followingBottom {
                arbitrator.beginForegroundRecovery()
                settleToBottomWithoutRebuild()
            } else {
                verifyForegroundViewport()
            }
        case .recoverStranded:
            guard !environment.messages().isEmpty else { return }
            switch arbitrator.resolveStrandedViewport() {
            case .deferToForegroundVerification:
                return
            case .rebuildAtBottom:
                rebuild(reanchor: false)
            case .settleAtBottomWithoutRebuild:
                settleToBottomWithoutRebuild()
            }
        case .repinAfterMeasurement:
            guard followLatch.isFollowing,
                  repinBudget.consumeIfAllowed(contentHeight: adapter?.measuredContentHeight ?? 1) else { return }
            repinToBottom()
        }
    }

    static let keyboardFollowDelayMs = 100
    static let jumpSettleDelayMs = 350
    static let jumpRetrySettleDelayMs = 150

    /// Debug builds only: `--demo-slow-anchor-restore` stretches the restore's retry window
    /// twenty times, so a UI test can act while a restore is still landing.
    static let anchorRestoreDelayScale: Int = {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains("--demo-slow-anchor-restore") ? 20 : 1
        #else
        return 1
        #endif
    }()

    // MARK: - Events

    func handle(_ event: ChatScrollEvent) {
        switch event {
        case let .mount(sessionKey):
            mount(sessionKey: sessionKey)
        case let .sessionWillChange(oldKey):
            if let oldKey, oldKey == mountedSessionKey {
                rememberAnchor(sessionKey: oldKey, messages: environment.messagesForSession(oldKey))
                mountedSessionKey = nil
            }
            cancelVerification()
            arbitrator.resetForSessionOrBackground()
        case .disappeared:
            if let key = mountedSessionKey {
                rememberAnchor(sessionKey: key, messages: environment.messagesForSession(key))
                mountedSessionKey = nil
            }
            cancelAll()
        case let .messagesArrived(oldTailId, newTailId):
            messagesArrived(oldTailId: oldTailId, newTailId: newTailId)
        case .timelineReshaped:
            timelineReshaped()
        case .placementRequested:
            placementRequested()
        case .streamDeltaArrived:
            // Assigning an unchanged value still notifies observers: once per streamed batch.
            if !hasUnseenBottomContent, environment.isStreaming(), !followLatch.isFollowing {
                hasUnseenBottomContent = true
            }
        case let .streamingChanged(streaming):
            guard followLatch.isFollowing, !isUserScrolling else { return }
            // Clear an exhausted re-pin budget when the stream ends and land flush, so a long
            // reply cannot finish parked slightly short of the bottom.
            if !streaming { repinBudget.reset() }
            adapter?.scrollToBottom(animated: false)
        case .userRequestedBottom:
            userRequestedBottom()
        case .sceneEnteredBackground:
            rememberCurrentAnchor()
            cancelVerification()
            arbitrator.resetForSessionOrBackground()
            gate.didEnterBackground()
        case .sceneBecameInactive:
            gate.didBecomeInactive()
        case .sceneBecameActive:
            if gate.didBecomeActive() {
                perform(.foregroundRecover(followingBottom: followLatch.isFollowing))
            }
        case let .lockChanged(locked):
            if gate.setLocked(locked) {
                perform(.foregroundRecover(followingBottom: followLatch.isFollowing))
            }
        case let .scrollPhaseChanged(old, new):
            scrollPhaseChanged(from: old, to: new)
        case let .bucketChanged(bucket):
            bucketChanged(bucket)
        case let .keyboardChanged(active):
            if active { perform(.keyboardShown) }
        }
    }

    // MARK: - Lifecycle

    func mount(sessionKey: String?) {
        if let pending = pendingRecoveryRemount {
            pendingRecoveryRemount = nil
            if sessionKey == mountedSessionKey {
                // The surface a recovery rebuild remounted: same session, so the rebuild budget,
                // the recovery window and any foreground verification carry over.
                adapter?.resetMeasurements()
                landAfterRebuild(reanchor: pending == .anchor)
                return
            }
        }
        if let previousKey = mountedSessionKey, previousKey != sessionKey {
            rememberAnchor(sessionKey: previousKey, messages: environment.messagesForSession(previousKey))
        }
        mountedSessionKey = sessionKey
        intentEpoch &+= 1
        arbitrator.resetForSessionOrBackground()
        adapter?.resetMeasurements()
        resetForSession(sessionKey)
        guard !environment.messages().isEmpty else { return }
        applyInitialPlacement()
    }

    func resetForSession(_ sessionKey: String?) {
        cancelAll()
        placement.adoptSession(sessionKey)
        followLatch = HCChatScrollPolicy.resolveFollow(current: followLatch, event: .reset)
        isNearBottom = true
        isFarFromBottom = false
        isWithinReArmOfBottom = true
        isUserScrolling = false
        repinBudget.reset()
        hasUnseenBottomContent = false
        unseenCount = 0
        hasSettledInitialScroll = false
        lastSeenTailId = environment.messages().last?.id
    }

    // MARK: - Content

    func userRequestedBottom() {
        // An explicit "take me to the newest message": a restore still landing on the remembered
        // row must not pull the list back up afterwards.
        cancelAll()
        markFollowingBottom()
        clearCurrentAnchor()
        let messages = environment.messages()
        let tailId = messages.last?.id
        let behavior = HCChatScrollPolicy.resolveBottomScroll(
            hasMessages: !messages.isEmpty,
            hasSettledInitialScroll: hasSettledInitialScroll,
            previousTailId: lastSeenTailId,
            newTailId: tailId
        )
        lastSeenTailId = tailId
        switch behavior {
        case .ignore:
            break
        case .settleWithoutAnimation:
            settleInitialScrollToBottom()
        case .animateToBottom:
            adapter?.scrollToBottom(animated: !environment.reduceMotion())
        }
    }

    func placementRequested() {
        // The mount owns the first placement of a newly selected session; SwiftUI may deliver
        // this event before it in the same update.
        guard placement.acceptsEvents(forActiveSession: environment.activeSessionKey()) else { return }
        let messages = environment.messages()
        switch HCChatScrollPolicy.resolvePlacementRequest(
            hasMessages: !messages.isEmpty,
            hasSettledInitialScroll: hasSettledInitialScroll,
            isFollowingBottom: followLatch.isFollowing
        ) {
        case .ignore:
            break
        case .applyInitialPlacement:
            lastSeenTailId = messages.last?.id
            perform(.initial)
        case .followBottom:
            let tailId = messages.last?.id
            if tailId != lastSeenTailId {
                lastSeenTailId = tailId
                adapter?.scrollToBottom(animated: !environment.reduceMotion() && !environment.isStreaming())
            }
        }
    }

    func messagesArrived(oldTailId: String?, newTailId: String?) {
        guard placement.acceptsEvents(forActiveSession: environment.activeSessionKey()) else { return }
        guard let newTailId else {
            lastSeenTailId = nil
            return
        }
        let messages = environment.messages()
        let behavior = HCChatScrollPolicy.resolveBottomScroll(
            hasMessages: !messages.isEmpty,
            hasSettledInitialScroll: hasSettledInitialScroll,
            previousTailId: oldTailId,
            newTailId: newTailId
        )
        let appended = HCUnseenMessageCounter.appendedCount(previousTailId: lastSeenTailId, messages: messages)
        lastSeenTailId = newTailId
        switch behavior {
        case .ignore:
            break
        case .settleWithoutAnimation:
            // Already landed and following the newest message: stay there. Re-applying a
            // remembered anchor here would pull a reader at the bottom back into history.
            let wasSettled = hasSettledInitialScroll
            let wasFollowing = followLatch.isFollowing
            markFollowingBottom()
            switch HCChatScrollPolicy.resolveContentArrivalLanding(
                hasSettledInitialScroll: wasSettled,
                isFollowingBottom: wasFollowing
            ) {
            case .stayAtBottom:
                cancelPlacementWork(keepVerification: true)
                settleInitialScrollToBottom()
            case .applyInitialPlacement:
                perform(.initial)
            }
        case .animateToBottom:
            if followLatch.isFollowing {
                // Land without animation during streaming so bottom-pin stays active without 300ms bounce.
                adapter?.scrollToBottom(animated: !environment.reduceMotion() && !environment.isStreaming())
            } else if appended > 0 {
                hasUnseenBottomContent = true
                unseenCount += appended
            }
        }
    }

    // MARK: - User scrolling and geometry

    /// A finger on the list ends following the bottom; letting go there (or coasting back to
    /// it) starts following again. Geometry buckets alone cannot tell: a drag that starts and
    /// ends far from the bottom never changes the bucket.
    func scrollPhaseChanged(
        from oldPhase: HCChatScrollPolicy.ScrollPhaseKind,
        to newPhase: HCChatScrollPolicy.ScrollPhaseKind
    ) {
        let result = HCChatScrollPolicy.resolveUserScrollPhase(
            wasUserScrolling: isUserScrolling,
            oldPhase: oldPhase,
            newPhase: newPhase,
            allowIdleDeceleration: environment.allowsIdleDeceleration,
            isProgrammaticPlacement: placement.isSettlingToBottom || placement.isRestoringAnchor
                || isProgrammaticJump || isRepinning
        )
        isUserScrolling = result.isUserScrolling
        switch result.transition {
        case .none:
            break
        case .began:
            perform(.reading)
        case .ended:
            let isStranded = adapter?.viewportOverlapsContent == false
            let atBottom = !isStranded && (
                isWithinReArmOfBottom
                    || (adapter?.distanceFromBottom.map { $0 <= HCChatScrollPolicy.followReArmThreshold } ?? false)
            )
            followLatch = HCChatScrollPolicy.resolveFollow(current: followLatch, event: .userScrollEnd(isAtBottom: atBottom))
            setNearBottom(followLatch.isFollowing)
            // Persist as soon as a gesture settles so a hard termination still restores.
            rememberCurrentAnchor()
            // A gesture that comes to rest past the content (blank list) recovers here too:
            // the bucket safety net only fires when the bucket changes, so an already stranded
            // viewport otherwise stays black until the user taps "scroll to bottom".
            if isStranded { perform(.recoverStranded) }
        }
    }

    func bucketChanged(_ bucket: HCChatScrollPolicy.BottomBucket) {
        if !bucket.isStranded, adapter?.hasVisibleRows == true {
            arbitrator.markViewportVisible()
        }
        if isWithinReArmOfBottom != bucket.isWithinReArm { isWithinReArmOfBottom = bucket.isWithinReArm }
        if isFarFromBottom != bucket.isFarFromBottom { isFarFromBottom = bucket.isFarFromBottom }
        let representativeDistance: CGFloat = bucket.isWithinReArm
            ? 0
            : (bucket.isFarFromBottom
                ? HCChatScrollPolicy.streamingBottomDetectionThreshold + 1
                : HCChatScrollPolicy.followReArmThreshold + 1)
        let next: HCChatScrollPolicy.FollowLatch
        if isUserScrolling {
            next = HCChatScrollPolicy.resolveFollow(
                current: followLatch,
                event: .geometryChanged(
                    distanceFromBottom: representativeDistance,
                    isStreaming: environment.isStreaming(),
                    isUserInteracting: true
                )
            )
        } else if bucket.isWithinReArm, !placement.isRestoringAnchor {
            next = HCChatScrollPolicy.resolveFollow(current: followLatch, event: .reset)
        } else {
            next = followLatch
        }
        if followLatch != next { followLatch = next }
        setNearBottom(followLatch.isFollowing)

        // Late `LazyVStack` row measurement can push the bottom below a following viewport.
        if bucket.isWithinReArm {
            repinBudget.reset()
        } else if HCChatScrollPolicy.shouldRepinToBottom(
            isWithinReArm: bucket.isWithinReArm,
            isStranded: bucket.isStranded,
            isFollowingBottom: followLatch.isFollowing,
            isUserScrolling: isUserScrolling,
            hasSettledInitialScroll: hasSettledInitialScroll,
            isProgrammaticJump: isProgrammaticJump || placement.isRestoringAnchor
        ) {
            perform(.repinAfterMeasurement)
        }
        // Blank chat safety net: content exists but the viewport sits entirely outside it.
        if bucket.isStranded {
            perform(.recoverStranded)
        }
    }

    // MARK: - Placement

    func applyInitialPlacement() {
        let placementTarget = environment.activeSessionKey().map(environment.initialPlacement) ?? .bottom
        switch placementTarget {
        case .bottom:
            settleInitialScrollToBottom()
        case let .anchor(messageId):
            settleToRememberedAnchor(messageId)
        }
    }

    /// Restores a remembered reading row without animation, then verifies it against geometry:
    /// rows above the anchor are measured as they appear and can shove it off-screen.
    func settleToRememberedAnchor(_ messageId: String) {
        hasSettledInitialScroll = true
        let run = placement.begin(.anchor)
        // The reader was not at the bottom: do not follow new output from here.
        followLatch = HCChatScrollPolicy.resolveFollow(current: followLatch, event: .userScrollBegin)
        isNearBottom = false
        adapter?.scrollTo(messageId, anchor: .top, animated: false)
        let scale = Self.anchorRestoreDelayScale
        startPlacementTask(run) { controller in
            await Task.yield()
            guard controller.isLive(run), !controller.isUserScrolling else { return }
            controller.adapter?.scrollTo(messageId, anchor: .top, animated: false)
            guard await controller.wait(ms: 80 * scale, run: run), !controller.isUserScrolling else { return }
            controller.adapter?.scrollTo(messageId, anchor: .top, animated: false)
            var tracker = HCChatScrollPolicy.AnchorRestoreTracker(requiredStableTicks: 2)
            let maxTicks = HCChatScrollPolicy.anchorRestoreMaxTicks
            for tick in 0..<maxTicks {
                let baseDelay = tick == 0
                    ? HCChatScrollPolicy.anchorRestoreFirstTickDelayMs
                    : HCChatScrollPolicy.anchorRestoreTickIntervalMs
                guard await controller.wait(ms: baseDelay * scale, run: run) else { return }
                guard let adapter = controller.adapter else { return }
                switch tracker.record(
                    isAnchorOnScreen: adapter.isOnScreen(messageId),
                    isAnchorAligned: adapter.isAnchorAligned(messageId),
                    hasVisibleRows: adapter.hasVisibleRows,
                    viewportOverlapsContent: adapter.viewportOverlapsContent,
                    contentHeight: adapter.measuredContentHeight,
                    canRetry: tick + 1 < maxTicks,
                    isUserScrolling: controller.isUserScrolling
                ) {
                case .abortedByUser:
                    return
                case .landed, .keepPosition:
                    controller.arbitrator.markViewportVisible()
                    return
                case .waitForStability:
                    continue
                case .retryCenter:
                    adapter.scrollTo(messageId, anchor: .center, animated: false)
                case .retryTop:
                    adapter.scrollTo(messageId, anchor: .top, animated: false)
                case .fallBackToBottom:
                    controller.placement.finish(run)
                    controller.perform(.recoverStranded)
                    return
                }
            }
        }
    }

    /// Lands on the newest message of a freshly built list. Requires consecutive stable ticks
    /// at an unchanged content height, and yields to any manual scroll immediately.
    func settleInitialScrollToBottom() {
        hasSettledInitialScroll = true
        guard !isUserScrolling else { return }
        let run = placement.begin(.bottom)
        adapter?.scrollToBottom(animated: false)
        startPlacementTask(run) { controller in
            await Task.yield()
            guard controller.isLive(run), !controller.isUserScrolling, controller.followLatch.isFollowing else { return }
            controller.scrollToBottomNudgingTail()
            await controller.runBottomSettle(
                run: run,
                maxTicks: HCChatScrollPolicy.bottomSettleMaxTicks,
                sleepsBeforeEachTick: true
            )
        }
    }

    /// User-initiated jump to the newest message: animates, then runs a bounded settle pass so
    /// jumping across unmeasured rows cannot undershoot.
    func jumpToBottomAndSettle() {
        markFollowingBottom()
        clearCurrentAnchor()
        scrollActionCount += 1
        hasSettledInitialScroll = true
        let run = placement.begin(.bottom)
        let reduceMotion = environment.reduceMotion()
        adapter?.scrollToBottom(animated: !reduceMotion)
        startPlacementTask(run) { controller in
            if reduceMotion {
                await Task.yield()
            } else {
                guard await controller.wait(ms: HCChatScrollPolicy.jumpToBottomAnimationDelayMs, run: run) else { return }
            }
            await controller.runBottomSettle(
                run: run,
                maxTicks: HCChatScrollPolicy.jumpToBottomSettleMaxAttempts,
                sleepsBeforeEachTick: false
            )
        }
    }

    func runBottomSettle(run: HCChatPlacementRuns.Token, maxTicks: Int, sleepsBeforeEachTick: Bool) async {
        var tracker = HCChatScrollPolicy.BottomSettleTracker(requiredStableTicks: 2)
        var issuedScrollOnFinalTick = false
        for tick in 0..<maxTicks {
            if sleepsBeforeEachTick {
                guard await wait(ms: HCChatScrollPolicy.bottomSettleTickIntervalMs, run: run) else { return }
            }
            guard isLive(run), followLatch.isFollowing else { return }
            switch recordBottomSettleSample(&tracker) {
            case .abortedByUser:
                return
            case .settled:
                applyBottomSettleCompleted()
                return
            case .waitForStability:
                if let distance = adapter?.distanceFromBottom {
                    syncBottomState(distanceFromBottom: distance, isStranded: isGeometryStranded)
                }
            case .scrollAgain:
                scrollToBottomNudgingTail()
                if tick == maxTicks - 1 { issuedScrollOnFinalTick = true }
            }
            if !sleepsBeforeEachTick, tick < maxTicks - 1 {
                guard await wait(ms: HCChatScrollPolicy.bottomSettleTickIntervalMs, run: run) else { return }
            }
        }
        if issuedScrollOnFinalTick {
            // Give the final hop one more tick to deliver geometry before judging it.
            guard await wait(ms: HCChatScrollPolicy.bottomSettleTickIntervalMs, run: run),
                  followLatch.isFollowing else { return }
            switch HCChatScrollPolicy.resolveFinalBottomSettleSample(recordBottomSettleSample(&tracker)) {
            case .abortByUser:
                return
            case .completeSettled:
                applyBottomSettleCompleted()
                return
            case .runPostSettleRecovery:
                break
            }
        }
        placement.finish(run)
        handlePostBottomSettle()
    }

    func applyBottomSettleCompleted() {
        arbitrator.markViewportVisible()
        if let distance = adapter?.distanceFromBottom {
            syncBottomState(distanceFromBottom: distance, isStranded: isGeometryStranded)
        }
        repinBudget.reset()
    }

    func handlePostBottomSettle() {
        switch HCChatScrollPolicy.resolvePostBottomSettle(
            viewportOverlapsContent: adapter?.viewportOverlapsContent,
            hasVisibleRows: adapter?.hasVisibleRows ?? false,
            hasMessages: !environment.messages().isEmpty,
            isUserScrolling: isUserScrolling,
            hasTrailingNonMessageContent: environment.hasTrailingNonMessageContent(),
            arbitrator: &arbitrator
        ) {
        case .rebuildAtBottom:
            rebuild(reanchor: false)
        case let .giveUp(isStranded), let .syncOnly(isStranded):
            if isStranded || adapter?.distanceFromBottom != nil {
                syncBottomState(distanceFromBottom: adapter?.distanceFromBottom, isStranded: isStranded)
            }
        }
    }

    func recordBottomSettleSample(
        _ tracker: inout HCChatScrollPolicy.BottomSettleTracker
    ) -> HCChatScrollPolicy.BottomSettleAction {
        guard let adapter else { return .abortedByUser }
        let distance = adapter.distanceFromBottom
        let isLastMessageOnScreen = environment.messages().last.map { adapter.isOnScreen($0.id) } ?? true
        let landed = HCChatScrollPolicy.isBottomSettleComplete(
            distanceFromBottom: distance,
            hasVisibleRows: adapter.hasVisibleRows,
            viewportOverlapsContent: adapter.viewportOverlapsContent,
            hasTrailingNonMessageContent: environment.hasTrailingNonMessageContent(),
            isLastMessageOnScreen: isLastMessageOnScreen
        )
        return tracker.record(
            distanceFromBottom: distance,
            contentHeight: adapter.measuredContentHeight,
            tailOnScreen: landed,
            isUserScrolling: isUserScrolling
        )
    }

    /// A blank viewport, or a jump that stopped short of the newest row: aim at the last row
    /// first so real content materializes, then snap to the bottom edge.
    func scrollToBottomNudgingTail() {
        guard let adapter else { return }
        let messages = environment.messages()
        let needsTailNudge = isGeometryStranded
            || (!environment.hasTrailingNonMessageContent()
                && (!adapter.hasVisibleRows || messages.last.map { !adapter.isOnScreen($0.id) } == true))
        if needsTailNudge, let tailId = messages.last?.id {
            adapter.scrollTo(tailId, anchor: .bottom, animated: false)
        }
        adapter.scrollToBottom(animated: false)
    }

    func settleToBottomWithoutRebuild() {
        markFollowingBottom(clearUnseen: false)
        settleInitialScrollToBottom()
    }

    // MARK: - Helpers

    /// A jump on purpose stops following new output so no re-pin pulls the list back mid-animation.
    func beginProgrammaticJump() {
        followLatch = HCChatScrollPolicy.resolveFollow(current: followLatch, event: .userScrollBegin)
        isNearBottom = false
        isProgrammaticJump = true
    }

    func endProgrammaticJump() {
        isProgrammaticJump = false
    }

    func startPlacementTask(
        _ run: HCChatPlacementRuns.Token,
        _ body: @escaping @MainActor (ChatScrollController) async -> Void
    ) {
        placementTask?.cancel()
        placementTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.placement.isCurrent(run) { self.placementTask = nil }
                self.placement.finish(run)
            }
            await body(self)
        }
    }

    func isLive(_ run: HCChatPlacementRuns.Token) -> Bool {
        !Task.isCancelled && placement.isCurrent(run)
    }

    /// Sleeps on the injected clock; `false` when the run was superseded meanwhile.
    func wait(ms: Int, run: HCChatPlacementRuns.Token) async -> Bool {
        try? await clock.sleep(for: .milliseconds(ms))
        return isLive(run)
    }

    var isGeometryStranded: Bool { adapter?.viewportOverlapsContent == false }

    func markFollowingBottom(clearUnseen: Bool = true) {
        followLatch = HCChatScrollPolicy.resolveFollow(current: followLatch, event: .reset)
        isNearBottom = true
        isFarFromBottom = false
        if clearUnseen {
            hasUnseenBottomContent = false
            unseenCount = 0
        }
    }

    func setNearBottom(_ near: Bool) {
        guard isNearBottom != near else { return }
        isNearBottom = near
        if near { hasUnseenBottomContent = false }
    }

    func syncBottomState(distanceFromBottom distance: CGFloat?, isStranded: Bool) {
        let next = HCChatScrollPolicy.resolveBottomSync(
            distanceFromBottom: distance,
            isStranded: isStranded,
            currentFollowLatch: followLatch,
            currentIsNearBottom: isNearBottom,
            isRestoringAnchor: placement.isRestoringAnchor,
            isUserScrolling: isUserScrolling
        )
        if isWithinReArmOfBottom != next.isWithinReArmOfBottom { isWithinReArmOfBottom = next.isWithinReArmOfBottom }
        if isFarFromBottom != next.isFarFromBottom { isFarFromBottom = next.isFarFromBottom }
        if followLatch != next.followLatch { followLatch = next.followLatch }
        if isNearBottom != next.isNearBottom { isNearBottom = next.isNearBottom }
        if next.clearsUnseenBottomContent { hasUnseenBottomContent = false }
    }

    // MARK: - Read anchors

    func rememberAnchor(sessionKey: String?, messages: [ChatMessage]) {
        guard let sessionKey, !messages.isEmpty else { return }
        switch HCChatScrollPolicy.anchorToRemember(
            isFollowingBottom: followLatch.isFollowing,
            topVisibleMessageId: adapter?.topVisibleId(in: messages),
            isRestoringAnchor: placement.isRestoringAnchor
        ) {
        case .keep:
            break
        case .clear:
            environment.rememberAnchor(nil, sessionKey)
        case let .set(messageId):
            environment.rememberAnchor(messageId, sessionKey)
        }
    }

    func rememberCurrentAnchor() {
        guard let key = HCChatScrollPolicy.anchorPersistenceTarget(
            mountedSurfaceSessionKey: mountedSessionKey,
            activeSessionKey: environment.activeSessionKey()
        ) else { return }
        rememberAnchor(sessionKey: key, messages: environment.messages())
    }

    func clearCurrentAnchor() {
        guard let key = environment.activeSessionKey() else { return }
        environment.rememberAnchor(nil, key)
    }
}
