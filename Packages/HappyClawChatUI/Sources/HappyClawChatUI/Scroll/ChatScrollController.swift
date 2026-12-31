import CoreGraphics
import Foundation
import HappyClawCore
import HappyClawKit
import Observation

/// Owns every programmatic movement of the chat list.
///
/// The view forwards typed events (`handle(_:)`) and the jump button's request
/// (`perform(.followBottom)`); the controller turns them into scroll intents, runs each with a
/// clear supersession rule (see `ChatScrollIntent`), and verifies landings against the
/// adapter's measured geometry. All waiting goes through the injected clock, so tests drive
/// every retry loop with a manual clock instead of real time.
@MainActor
@Observable
public final class ChatScrollController {
    // MARK: Rendered state

    public private(set) var isNearBottom = true
    public private(set) var isFarFromBottom = false
    public private(set) var isWithinReArmOfBottom = true
    public private(set) var followLatch = HCChatScrollPolicy.FollowLatch()
    public private(set) var hasUnseenBottomContent = false
    public private(set) var unseenCount = 0
    /// Bumped on every user jump to the bottom (drives the haptic in the view).
    public private(set) var scrollActionCount = 0
    /// Bumped on every fresh user drag start so a view side-effect observer can retry visible
    /// older-paging sentinels without storing a view-retaining closure on the controller.
    public private(set) var olderPagingDragRetryCount = 0
    /// How many times the engine was asked to re-materialize a blank viewport.
    public private(set) var rebuildCount = 0
    public func noteRebuild() { rebuildCount += 1 }
    public func noteUnseenMessages(_ count: Int) {
        hasUnseenBottomContent = true
        unseenCount += count
    }
    /// Bumped by every user or placement intent and every mount; stale page loads check it.
    public var intentEpoch = 0
    /// How to land once a remounting engine reports its new surface for the same session.
    public enum RecoveryRemount: Equatable { case bottom, anchor }
    public var pendingRecoveryRemount: RecoveryRemount?
    /// Mirrors `placement.isSettlingToBottom` for the jump button.
    public private(set) var isSettlingToBottom = false

    // MARK: Bookkeeping (never rendered)

    @ObservationIgnored public let clock: any Clock<Duration>
    @ObservationIgnored public weak var adapter: (any ChatListViewportAdapter)?
    @ObservationIgnored public var environment: ChatScrollEnvironment = .inert
    @ObservationIgnored public var placement = HCChatPlacementRuns() {
        didSet {
            let settling = placement.isSettlingToBottom
            if isSettlingToBottom != settling { isSettlingToBottom = settling }
        }
    }
    @ObservationIgnored public private(set) var isProgrammaticJump = false
    @ObservationIgnored public private(set) var hasSettledInitialScroll = false
    @ObservationIgnored public var lastSeenTailId: String?
    @ObservationIgnored public var lastSeenTailSendKey: String?
    /// Tracks streaming transitions so the terminal message landing right as a stream finishes
    /// settles without a 300ms animation fighting `streamingChanged(false)` (GH #316).
    @ObservationIgnored public var wasStreaming = false
    @ObservationIgnored public var suppressNextTailAnimation = false
    @ObservationIgnored public var suppressTailAnimationTask: Task<Void, Never>?
    public static let streamEndAnimationSuppressionMs = 600
    @ObservationIgnored public private(set) var isUserScrolling = false
    /// Observable scroll-activity gate read only by leaf user-bubble text selection modifiers.
    @ObservationIgnored public let selectionGate = ChatScrollSelectionGate()
    @ObservationIgnored public var repinBudget = HCChatScrollPolicy.BottomRepinBudget()
    @ObservationIgnored public var repinToken: UInt64 = 0
    @ObservationIgnored public var repinTask: Task<Void, Never>?
    @ObservationIgnored public var placementTask: Task<Void, Never>?
    @ObservationIgnored public var jumpTask: Task<Void, Never>?
    @ObservationIgnored public var keyboardTask: Task<Void, Never>?
    @ObservationIgnored public var verifyTask: Task<Void, Never>?
    @ObservationIgnored public private(set) var mountedSessionKey: String?
    @ObservationIgnored public var arbitrator = HCChatSurfaceRecoveryArbitrator()
    @ObservationIgnored public var gate = HCChatForegroundGate()
    /// Bounded automatic older-history paging budget: resets on fresh user drags or when the oldest
    /// row moves off screen, preventing permanent upward pagination stalls.
    @ObservationIgnored public var olderPagingBudget = HCChatOlderPagingBudget()
    /// Optional host callback invoked when a fresh user drag begins so an already-visible `.loadOlder`
    /// sentinel can immediately retry paging without waiting for a new `willDisplay` / `onAppear`.
    @ObservationIgnored public var onOlderPagingDragRetry: (() -> Void)?
    /// Captured pre-rebuild restoration plan carried across a remounting surface rebuild.
    @ObservationIgnored public var pendingRebuildRestorePlan: HCChatScrollRecoveryPolicy.RebuildRestorePlan?
    /// Tracks whether the user intentionally positioned the viewport slightly above the newest edge
    /// during streaming (`< 100pt` glance) so offset-adjustment protection stays active.
    @ObservationIgnored public var isUserPositionedGlance = false

    public init(clock: any Clock<Duration> = ContinuousClock()) {
        self.clock = clock
    }

    public func attach(_ adapter: any ChatListViewportAdapter) {
        self.adapter = adapter
    }

    public var isRestoringAnchor: Bool { placement.isRestoringAnchor }
    public var isRepinning: Bool { repinTask != nil }
    public var isVerifyingForeground: Bool { verifyTask != nil }
    public var hasPendingPlacement: Bool { placementTask != nil }

    public var showsJumpToBottom: Bool {
        HCChatScrollPolicy.shouldShowJumpToBottomButton(
            hasContent: !environment.messages().isEmpty || environment.hasTrailingNonMessageContent(),
            isWithinReArmOfBottom: isWithinReArmOfBottom,
            isFarFromBottom: isFarFromBottom,
            isFollowingBottom: followLatch.isFollowing,
            isSettlingToBottom: placement.isSettlingToBottom
        )
    }

    // MARK: - Intents

    public func perform(_ intent: ChatScrollIntent) {
        if intent.kind != .automatic { intentEpoch &+= 1 }
        switch intent.kind {
        case .user:
            cancelAll()
            adapter?.cancelPendingCommands()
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
                  !isHoldingStreamingGlance,
                  !isUserPositionedGlance,
                  repinBudget.consumeIfAllowed(contentHeight: adapter?.measuredContentHeight ?? 1) else { return }
            repinToBottom()
        }
    }

    public static let keyboardFollowDelayMs = 100
    public static let jumpSettleDelayMs = 350
    public static let jumpRetrySettleDelayMs = 150

    /// Debug builds only: `--demo-slow-anchor-restore` stretches the restore's retry window
    /// twenty times, so a UI test can act while a restore is still landing.
    public static let anchorRestoreDelayScale: Int = {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains("--demo-slow-anchor-restore") ? 20 : 1
        #else
        return 1
        #endif
    }()

    // MARK: - Events

    public func handle(_ event: ChatScrollEvent) {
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
            selectionGate.reset()
            cancelAll()
        case let .messagesArrived(oldTailId, newTailId):
            messagesArrived(oldTailId: oldTailId, newTailId: newTailId)
        case .timelineReshaped:
            timelineReshaped()
        case .placementRequested:
            placementRequested()
        case .streamDeltaArrived:
            disengageStreamingGlanceIfBeyondThreshold()
            // Assigning an unchanged value still notifies observers: once per streamed batch.
            if !hasUnseenBottomContent, environment.isStreaming(), !followLatch.isFollowing {
                hasUnseenBottomContent = true
            }
        case let .streamingChanged(streaming):
            let wasGlancing = isHoldingStreamingGlance || isUserPositionedGlance
            if streaming {
                wasStreaming = true
                clearSuppressNextTailAnimation()
            } else {
                if wasStreaming { armSuppressNextTailAnimation() }
                wasStreaming = false
                isUserPositionedGlance = false
            }
            guard followLatch.isFollowing, !isUserScrolling, !wasGlancing else { return }
            // Clear an exhausted re-pin budget when the stream ends and land flush, so a long
            // reply cannot finish parked slightly short of the bottom. Only skip when already flush
            // on stream END (on stream START SwiftUI may not have reported the new live row yet).
            if !streaming {
                repinBudget.reset()
                if let dist = adapter?.distanceFromBottom, dist <= 0.5 { return }
            }
            adapter?.scrollToBottom(animated: false)
        case .userRequestedBottom:
            userRequestedBottom()
        case .sceneEnteredBackground:
            rememberCurrentAnchor()
            selectionGate.reset()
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

    public func mount(sessionKey: String?) {
        if let pending = pendingRecoveryRemount {
            pendingRecoveryRemount = nil
            let plan = pendingRebuildRestorePlan
            pendingRebuildRestorePlan = nil
            if sessionKey == mountedSessionKey {
                // The surface a recovery rebuild remounted: same session, so the rebuild budget,
                // the recovery window and any foreground verification carry over.
                selectionGate.reset()
                adapter?.resetMeasurements()
                landAfterRebuild(reanchor: pending == .anchor, plan: plan)
                return
            }
        }
        pendingRebuildRestorePlan = nil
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

    public func resetForSession(_ sessionKey: String?) {
        cancelAll()
        placement.adoptSession(sessionKey)
        followLatch = HCChatScrollPolicy.resolveFollow(current: followLatch, event: .reset)
        isNearBottom = true
        isFarFromBottom = false
        isWithinReArmOfBottom = true
        isUserScrolling = false
        isUserPositionedGlance = false
        olderPagingBudget.reset()
        selectionGate.reset()
        repinBudget.reset()
        hasUnseenBottomContent = false
        unseenCount = 0
        hasSettledInitialScroll = false
        let tail = environment.messages().last
        lastSeenTailId = tail?.id
        lastSeenTailSendKey = tail?.sendKey
        wasStreaming = environment.isStreaming()
        clearSuppressNextTailAnimation()
    }

    // MARK: - User scrolling and geometry

    /// A finger on the list ends following the bottom; letting go there (or coasting back to
    /// it) starts following again. Geometry buckets alone cannot tell: a drag that starts and
    /// ends far from the bottom never changes the bucket.
    public func scrollPhaseChanged(
        from oldPhase: HCChatScrollPolicy.ScrollPhaseKind,
        to newPhase: HCChatScrollPolicy.ScrollPhaseKind
    ) {
        selectionGate.update(scrollPhase: newPhase)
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
            olderPagingBudget.userDragged()
            olderPagingDragRetryCount &+= 1
            perform(.reading)
            onOlderPagingDragRetry?()
        case .ended:
            let isStranded = adapter?.viewportOverlapsContent == false
            let distance = adapter?.distanceFromBottom
            let atBottom = !isStranded && (
                isWithinReArmOfBottom
                    || (distance.map { $0 <= HCChatScrollPolicy.followReArmThreshold } ?? false)
            )
            // Preserve streaming glance protection strictly while streaming when the user glanced
            // slightly above the newest edge (`5pt < distance < 100pt`) without snapping to bottom.
            if environment.isStreaming(), !isStranded, let distance,
               distance > HCChatScrollRecoveryPolicy.rebuildSnapTolerance,
               distance < HCChatScrollRecoveryPolicy.streamingGlanceThreshold {
                isUserPositionedGlance = true
            } else if atBottom || !environment.isStreaming() {
                isUserPositionedGlance = false
            }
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

    /// True when the reader glanced slightly up (`< 100pt`) during streaming and offset-adjustment
    /// protection must prevent newly streamed lines from jumping the viewport.
    public var preservesStreamingGlanceOffset: Bool {
        let distance = adapter?.distanceFromBottom ?? 0
        return HCChatScrollRecoveryPolicy.preservesOffsetDuringStreamingGlance(
            isFollowing: followLatch.isFollowing,
            distanceFromBottom: distance,
            isUserPositioned: isUserPositionedGlance,
            isHolding: false,
            isJumping: isProgrammaticJump
        )
    }

    /// True ONLY when the reader intentionally paused slightly above the newest edge
    /// (`5pt < distance < 100pt`) while streaming — never when flush at the bottom edge — so
    /// collection layout preserves normal bottom following at the newest edge while keeping a
    /// short streaming glance steady.
    public var isHoldingStreamingGlance: Bool {
        guard environment.isStreaming(), let distance = adapter?.distanceFromBottom else { return false }
        return HCChatScrollRecoveryPolicy.isHoldingStreamingGlance(
            isFollowing: followLatch.isFollowing,
            distanceFromBottom: distance,
            isUserPositioned: isUserPositionedGlance,
            isHolding: false,
            isJumping: isProgrammaticJump
        )
    }

    /// True while layout passes must refrain from bottom-pinning an intentionally glanced reader
    /// (both within `< 100pt` and on the exact frame content crosses `>= 100pt` before async
    /// geometry reporting disengages `followLatch`).
    public var suppressesBottomPinForGlance: Bool {
        guard environment.isStreaming(),
              followLatch.isFollowing,
              isUserPositionedGlance,
              !isProgrammaticJump,
              let distance = adapter?.distanceFromBottom else { return false }
        return distance > HCChatScrollRecoveryPolicy.rebuildSnapTolerance
    }

    /// Disengages `followLatch` once a streaming glance drifts past `streamingGlanceThreshold`
    /// (`>= 100pt`), even when no coarse bottom bucket boundary was crossed (e.g. `90pt -> 110pt`).
    public func disengageStreamingGlanceIfBeyondThreshold() {
        guard isUserPositionedGlance,
              !isUserScrolling,
              let distance = adapter?.distanceFromBottom,
              distance >= HCChatScrollRecoveryPolicy.streamingGlanceThreshold else { return }
        isUserPositionedGlance = false
        followLatch = HCChatScrollPolicy.resolveFollow(current: followLatch, event: .userScrollBegin)
        setNearBottom(false)
    }

    public func bucketChanged(_ bucket: HCChatScrollPolicy.BottomBucket) {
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
        } else if bucket.isWithinReArm, !placement.isRestoringAnchor, adapter?.hasPendingRestore != true {
            next = HCChatScrollPolicy.resolveFollow(current: followLatch, event: .reset)
        } else {
            next = followLatch
        }
        if followLatch != next { followLatch = next }
        setNearBottom(followLatch.isFollowing)

        // If a reader who intentionally glanced slightly above bottom falls past the glance band
        // while content grows, disengage following instead of yanking them back to the newest edge.
        if !bucket.isWithinReArm {
            disengageStreamingGlanceIfBeyondThreshold()
        }

        // Late `LazyVStack` row measurement can push the bottom below a following viewport.
        if bucket.isWithinReArm {
            repinBudget.reset()
        } else if !isHoldingStreamingGlance, !isUserPositionedGlance, HCChatScrollPolicy.shouldRepinToBottom(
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

    public func applyInitialPlacement() {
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
    public func settleToRememberedAnchor(_ messageId: String) {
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
    public func settleInitialScrollToBottom() {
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
    public func jumpToBottomAndSettle() {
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

    public func runBottomSettle(run: HCChatPlacementRuns.Token, maxTicks: Int, sleepsBeforeEachTick: Bool) async {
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

    public func applyBottomSettleCompleted() {
        arbitrator.markViewportVisible()
        if let distance = adapter?.distanceFromBottom {
            syncBottomState(distanceFromBottom: distance, isStranded: isGeometryStranded)
        }
        repinBudget.reset()
    }

    public func handlePostBottomSettle() {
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

    public func recordBottomSettleSample(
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
    public func scrollToBottomNudgingTail() {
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

    public func settleToBottomWithoutRebuild() {
        markFollowingBottom(clearUnseen: false)
        settleInitialScrollToBottom()
    }

    // MARK: - Helpers

    /// A jump on purpose stops following new output so no re-pin pulls the list back mid-animation.
    public func beginProgrammaticJump() {
        followLatch = HCChatScrollPolicy.resolveFollow(current: followLatch, event: .userScrollBegin)
        isNearBottom = false
        isProgrammaticJump = true
    }

    public func endProgrammaticJump() {
        isProgrammaticJump = false
    }

    public func startPlacementTask(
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

    public func isLive(_ run: HCChatPlacementRuns.Token) -> Bool {
        !Task.isCancelled && placement.isCurrent(run)
    }

    /// Sleeps on the injected clock; `false` when the run was superseded meanwhile.
    public func wait(ms: Int, run: HCChatPlacementRuns.Token) async -> Bool {
        try? await clock.sleep(for: .milliseconds(ms))
        return isLive(run)
    }

    public var isGeometryStranded: Bool { adapter?.viewportOverlapsContent == false }

    public func markFollowingBottom(clearUnseen: Bool = true) {
        followLatch = HCChatScrollPolicy.resolveFollow(current: followLatch, event: .reset)
        isNearBottom = true
        isFarFromBottom = false
        isUserPositionedGlance = false
        if clearUnseen {
            hasUnseenBottomContent = false
            unseenCount = 0
        }
    }

    /// Marks the controller as settled off the bottom (e.g. after restoring a saved pre-rebuild gap).
    func markReadingOffBottom() {
        hasSettledInitialScroll = true
        followLatch = HCChatScrollPolicy.resolveFollow(current: followLatch, event: .userScrollBegin)
        isNearBottom = false
    }

    public func setNearBottom(_ near: Bool) {
        guard isNearBottom != near else { return }
        isNearBottom = near
        if near { hasUnseenBottomContent = false }
    }

    public func syncBottomState(distanceFromBottom distance: CGFloat?, isStranded: Bool) {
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
}
