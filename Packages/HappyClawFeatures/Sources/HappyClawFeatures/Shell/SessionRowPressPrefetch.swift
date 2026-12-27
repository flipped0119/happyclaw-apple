import Foundation
import SwiftUI
import HappyClawCore
import HappyClawKit
import HappyClawSession
#if canImport(UIKit)
import UIKit
#endif

/// Pure decision policy for touch-down session prefetching (BeforeTap / PM-487).
///
/// Deduplicates in-flight loads, skips the already-open/visible session and fresh authoritative
/// local hits, and enforces both per-session cooldown, concurrency cap, and global burst throttling.
struct SessionPressPrefetchPolicy: Equatable, Sendable {
    /// Minimum interval between triggering two press-prefetches across any rows.
    var minimumThrottleInterval: TimeInterval
    /// Minimum interval before re-prefetching the same session.
    var perSessionCooldown: TimeInterval
    /// Age window during which an authoritative in-memory message page is considered fresh.
    var freshnessWindow: TimeInterval
    /// Maximum number of concurrent background press-prefetches allowed at once.
    var maxConcurrentPrefetches: Int

    init(
        minimumThrottleInterval: TimeInterval = 0.25,
        perSessionCooldown: TimeInterval = 15.0,
        freshnessWindow: TimeInterval = 15.0,
        maxConcurrentPrefetches: Int = 2
    ) {
        self.minimumThrottleInterval = minimumThrottleInterval
        self.perSessionCooldown = perSessionCooldown
        self.freshnessWindow = freshnessWindow
        self.maxConcurrentPrefetches = max(1, maxConcurrentPrefetches)
    }

    enum Decision: Equatable, Sendable {
        case prefetch
        case skipUnavailable
        case skipActiveSession
        case skipInFlight
        case skipFreshLocalHit
        case skipPerSessionCooldown
        case skipGlobalThrottle
        case skipConcurrencyLimit
    }

    func evaluate(
        key: String,
        activeSessionKeys: Set<String>,
        hasAuthoritativeMessages: Bool,
        isInFlight: Bool,
        inFlightCount: Int,
        lastFreshAt: Date?,
        lastPrefetchedAt: Date?,
        lastGlobalTriggerAt: Date?,
        now: Date
    ) -> Decision {
        if activeSessionKeys.contains(key) {
            return .skipActiveSession
        }
        if isInFlight {
            return .skipInFlight
        }
        if hasAuthoritativeMessages,
           let lastFreshAt,
           now.timeIntervalSince(lastFreshAt) < freshnessWindow {
            return .skipFreshLocalHit
        }
        if let lastPrefetchedAt,
           now.timeIntervalSince(lastPrefetchedAt) < perSessionCooldown {
            return .skipPerSessionCooldown
        }
        if let lastGlobalTriggerAt,
           now.timeIntervalSince(lastGlobalTriggerAt) < minimumThrottleInterval {
            return .skipGlobalThrottle
        }
        if inFlightCount >= maxConcurrentPrefetches {
            return .skipConcurrencyLimit
        }
        return .prefetch
    }
}

/// Account-scoped coordinator for touch-down session prefetching.
///
/// Owned by `AccountSession` (never `AppStore`) so account close/switch cancels all in-flight
/// work through `AccountTaskScope` and multiple windows share deduplication state.
///
/// In-flight prefetches are intentionally NOT cancelled when another row is touched: `AppStore.loadSessionContent`
/// deduplicates on `sessionContentLoadsInFlight`, so cancelling a started 1-RTT load mid-flight could race with
/// an immediate tap on the original row or with a sibling iPad window opening it. Instead, concurrent prefetches
/// are bounded by `policy.maxConcurrentPrefetches` and cancelled cleanly on `cancelAll()` / `reset()` / account close.
@MainActor
final class SessionPressPrefetchCoordinator {
    let policy: SessionPressPrefetchPolicy
    private let clock: @MainActor () -> Date

    private struct InFlightEntry {
        let token: UUID
        let startedAt: Date
        let previousTimestamp: Date?
        let task: Task<Void, Never>
    }

    private var lastPrefetchedAtByKey: [String: Date] = [:]
    private var lastFreshAtByKey: [String: Date] = [:]
    private var lastGlobalTriggerAt: Date?
    private var inFlightTasksByKey: [String: InFlightEntry] = [:]
    private var resetEpoch: UInt64 = 0

    init(
        policy: SessionPressPrefetchPolicy = SessionPressPrefetchPolicy(),
        clock: @escaping @MainActor () -> Date = { Date() }
    ) {
        self.policy = policy
        self.clock = clock
    }

    var activeInFlightKeys: Set<String> { Set(inFlightTasksByKey.keys) }

    func hasFreshRecord(for key: String) -> Bool {
        lastFreshAtByKey[key] != nil
    }

    func hasCooldownRecord(for key: String) -> Bool {
        lastPrefetchedAtByKey[key] != nil
    }

    func isInFlight(for key: String) -> Bool {
        inFlightTasksByKey[key] != nil
    }

    func awaitInFlightTask(for key: String) async {
        if let task = inFlightTasksByKey[key]?.task {
            await task.value
        }
    }

    func awaitInFlightTasks() async {
        let tasks = inFlightTasksByKey.values.map(\.task)
        for task in tasks {
            await task.value
        }
    }

    /// Records that `key` was just opened or authoritatively hydrated so touch-down skips redundant work.
    func markFresh(key: String) {
        lastFreshAtByKey[key] = clock()
    }

    /// Evaluates policy, triggers local cache hydration when missing, and spawns a deduplicated
    /// remote prefetch if eligible. `fetchRemote` returns `true` only when the load populated
    /// authoritative messages, so transient failures never suppress retries.
    @discardableResult
    func trigger(
        key: String,
        activeSessionKeys: Set<String>,
        hasAuthoritativeMessages: Bool,
        storeAlreadyInFlight: Bool = false,
        hydrateCache: () -> Void,
        fetchRemote: @escaping @MainActor () async -> Bool,
        spawn: (@escaping @MainActor () async -> Void) -> Task<Void, Never>
    ) -> SessionPressPrefetchPolicy.Decision {
        let now = clock()
        let isInFlight = storeAlreadyInFlight || inFlightTasksByKey[key] != nil
        let decision = policy.evaluate(
            key: key,
            activeSessionKeys: activeSessionKeys,
            hasAuthoritativeMessages: hasAuthoritativeMessages,
            isInFlight: isInFlight,
            inFlightCount: inFlightTasksByKey.count,
            lastFreshAt: lastFreshAtByKey[key],
            lastPrefetchedAt: lastPrefetchedAtByKey[key],
            lastGlobalTriggerAt: lastGlobalTriggerAt,
            now: now
        )

        // Hydrate local disk/SQLite cache even when a global burst throttle or concurrency cap
        // defers network fetch, except when touching an already-open session or fresh local hit.
        if decision != .skipActiveSession && !hasAuthoritativeMessages {
            hydrateCache()
        }

        guard decision == .prefetch else {
            return decision
        }

        let previousTimestamp = lastPrefetchedAtByKey[key]
        let epoch = resetEpoch
        lastGlobalTriggerAt = now
        lastPrefetchedAtByKey[key] = now
        let token = UUID()

        var finishedSynchronously = false
        let task = spawn { [weak self] in
            let succeeded = await fetchRemote()
            finishedSynchronously = true
            guard let self else { return }
            if self.inFlightTasksByKey[key]?.token == token {
                self.inFlightTasksByKey.removeValue(forKey: key)
            }
            // Ignore late completions after `reset()` / account teardown.
            guard self.resetEpoch == epoch else { return }
            if Task.isCancelled || !succeeded {
                // Roll back per-session cooldown on cancellation or transient failure so a retry works.
                if self.lastPrefetchedAtByKey[key] == now {
                    self.lastPrefetchedAtByKey[key] = previousTimestamp
                }
            } else {
                self.lastFreshAtByKey[key] = self.clock()
            }
        }
        if !finishedSynchronously {
            inFlightTasksByKey[key] = InFlightEntry(
                token: token,
                startedAt: now,
                previousTimestamp: previousTimestamp,
                task: task
            )
        }
        return .prefetch
    }

    func cancelAll() {
        let snapshot = inFlightTasksByKey
        inFlightTasksByKey.removeAll()
        for (key, entry) in snapshot {
            // Roll back cooldown immediately so cancelling a task before it begins running never
            // leaves a stale cooldown stamp behind.
            if lastPrefetchedAtByKey[key] == entry.startedAt {
                lastPrefetchedAtByKey[key] = entry.previousTimestamp
            }
            entry.task.cancel()
        }
    }

    func reset() {
        resetEpoch &+= 1
        cancelAll()
        lastPrefetchedAtByKey.removeAll()
        lastFreshAtByKey.removeAll()
        lastGlobalTriggerAt = nil
    }
}

@MainActor
extension SceneSession {
    /// Non-blocking touch-down prefetch for a conversation or worker row.
    ///
    /// Hydrates disk/SQLite messages immediately and starts a deduplicated, throttled
    /// `loadSessionContent` inside `accountSession.taskScope` so lifting the finger opens
    /// the chat with messages already present.
    @discardableResult
    func prefetchSessionOnPress(workspaceJid: String, sessionId: String) -> SessionPressPrefetchPolicy.Decision {
        guard let session = accountSession, !session.isClosed else { return .skipUnavailable }
        let backing = session.store
        guard case .connected = backing.connectionState else { return .skipUnavailable }
        let key = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: sessionId)
        var visibleKeys = Set<String>()
        if let activeSessionKey {
            visibleKeys.insert(activeSessionKey)
        }
        for liveScene in environment.liveSceneSessions where liveScene.accountSession?.id == session.id {
            if let liveKey = liveScene.activeSessionKey {
                visibleKeys.insert(liveKey)
            }
        }
        let hasAuthoritative = backing.messagesBySessionKey[key] != nil
            && (backing.cachePlaceholderIdsBySessionKey[key]?.isEmpty ?? true)
        let alreadyInFlight = backing.sessionContentLoadsInFlight.contains(key)
        return session.sessionPressPrefetcher.trigger(
            key: key,
            activeSessionKeys: visibleKeys,
            hasAuthoritativeMessages: hasAuthoritative,
            storeAlreadyInFlight: alreadyInFlight,
            hydrateCache: {
                backing.scheduleHydrateCachedMessages(for: key)
            },
            fetchRemote: { [weak backing] in
                guard let backing else { return false }
                let reconcileGenBefore = backing.authoritativeMessageReconcileGenBySessionKey[key] ?? 0
                await backing.loadSessionContent(
                    workspaceJid: workspaceJid,
                    sessionId: sessionId,
                    key: key
                )
                guard !Task.isCancelled else { return false }
                let reconcileGenAfter = backing.authoritativeMessageReconcileGenBySessionKey[key] ?? 0
                let isAuthoritative = backing.messagesBySessionKey[key] != nil
                    && (backing.cachePlaceholderIdsBySessionKey[key]?.isEmpty ?? true)
                return isAuthoritative && reconcileGenAfter != reconcileGenBefore
            },
            spawn: { operation in
                session.taskScope.spawn(operation)
            }
        )
    }
}

extension View {
    /// Installs a non-interfering touch-down observer on iOS that fires `onPressReady` once a finger
    /// rests briefly (40 ms) on the row without scrolling or lifts as a quick tap.
    ///
    /// Uses `UIGestureRecognizerRepresentable` with a passive recognizer that never enters
    /// `.recognized`, never delays or cancels touches, and yields to `List` scrolling, swipe
    /// actions, buttons, and menus via `shouldRecognizeSimultaneouslyWith`.
    @ViewBuilder
    func hcSessionRowPressPrefetch(_ onPressReady: (@MainActor () -> Void)?) -> some View {
        #if canImport(UIKit)
        if let onPressReady {
            contentShape(Rectangle()).gesture(HCSessionRowBeforeTapGesture(onPressReady: onPressReady))
        } else {
            self
        }
        #else
        self
        #endif
    }
}

#if canImport(UIKit)
private struct HCSessionRowBeforeTapGesture: UIGestureRecognizerRepresentable {
    let onPressReady: @MainActor () -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> HCSessionRowRestRecognizer {
        let recognizer = HCSessionRowRestRecognizer()
        recognizer.delegate = context.coordinator
        recognizer.onPressReady = onPressReady
        return recognizer
    }

    func updateUIGestureRecognizer(_ recognizer: HCSessionRowRestRecognizer, context: Context) {
        recognizer.onPressReady = onPressReady
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }
    }
}

/// Passive touch observer that never enters `.recognized`, so it can neither win a touch nor delay
/// `List` scrolling, swipe actions, or button taps.
final class HCSessionRowRestRecognizer: UIGestureRecognizer {
    /// Longer than a flick stays within `slop`, shorter than a normal tap's dwell time (60–120 ms).
    static let restInterval: TimeInterval = 0.04
    static let slop: CGFloat = 5

    var onPressReady: @MainActor () -> Void = {}
    private var trackedTouch: UITouch?
    private var origin: CGPoint?
    private var timer: Timer?

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        guard trackedTouch == nil,
              touches.count == 1,
              let touch = touches.first,
              !Self.ancestorScrollViewIsMoving(from: view) else {
            quit()
            return
        }
        trackedTouch = touch
        origin = touch.location(in: nil)
        // Schedule in `.common` modes because the main run loop enters `.tracking` while a finger is down.
        let restTimer = Timer(timeInterval: Self.restInterval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.fireReady()
            }
        }
        RunLoop.main.add(restTimer, forMode: .common)
        timer = restTimer
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        guard let origin, let touch = trackedTouch, touches.contains(touch) else { return }
        let current = touch.location(in: nil)
        if hypot(current.x - origin.x, current.y - origin.y) > Self.slop {
            quit()
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        if let origin, let touch = trackedTouch, touches.contains(touch) {
            let current = touch.location(in: nil)
            if hypot(current.x - origin.x, current.y - origin.y) <= Self.slop {
                fireReady()
            }
        }
        quit()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        quit()
    }

    override func reset() {
        super.reset()
        stopTimer()
        trackedTouch = nil
    }

    private func fireReady() {
        guard origin != nil else { return }
        stopTimer()
        guard !Self.ancestorScrollViewIsMoving(from: view) else {
            state = .failed
            return
        }
        onPressReady()
    }

    private func quit() {
        stopTimer()
        state = .failed
    }

    private func stopTimer() {
        origin = nil
        timer?.invalidate()
        timer = nil
    }

    private static func ancestorScrollViewIsMoving(from view: UIView?) -> Bool {
        var current = view
        while let candidate = current {
            if let scrollView = candidate as? UIScrollView,
               scrollView.isDecelerating || scrollView.isDragging {
                return true
            }
            current = candidate.superview
        }
        return false
    }
}
#endif
