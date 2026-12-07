import Foundation
import HappyClawCore
import Observation

/// Everything the sync coordinator needs from the outside world. `AppStore` implements it; tests
/// use a counting fake. All requirements run on the main actor.
@MainActor
public protocol SyncTransport: AnyObject {
    var isSignedIn: Bool { get }
    var socketState: HCReconnectSocketState { get }
    /// A cold start painted the cache offline and still owes `me()` + socket bootstrap.
    var liveBootstrapPending: Bool { get }
    /// Sessions visible in any window, not just the owner's selection.
    var visibleSessionKeys: Set<String> { get }

    /// Finishes the deferred live bootstrap (it connects the socket; the socket outcome follows).
    func completeBootstrap() async
    /// Drops and reopens the socket; the outcome arrives through the socket entry points.
    func forceReconnect() async
    /// Refreshes one domain. `sessionKeys` is empty for `.inbox`, which is not session-scoped.
    func pull(_ domain: HCSyncDomain, sessionKeys: Set<String>) async
    func drainOutbox()
}

/// The single resume / catch-up entry point. Decisions come from `HCReconnectPlan`; this type
/// owns the clock, the waiting, cancellation and the guarantee that one recovery pulls each
/// domain at most once.
///
/// Phases:
/// - `live`: idle, nothing in flight.
/// - `suspended`: the app is in the background (or was, and has not come back yet).
/// - `resuming`: waiting for the socket outcome after a reconnect / bootstrap, or for a
///   `ws_resume_ack` after a connect that asked to resume.
/// - `syncing`: a resync (HTTP pulls) is running.
///
/// Transitions (`—` = ignored):
///
/// | entry                         | live                         | suspended              | resuming                                   | syncing   |
/// |-------------------------------|------------------------------|------------------------|--------------------------------------------|-----------|
/// | sceneDidEnterBackground       | → suspended                  | → suspended            | cancel → suspended                         | cancel → suspended |
/// | handle(.foreground)           | plan (normally `.none`)      | plan → resuming/syncing; `.none` → live | —                         | —         |
/// | handle(.networkRestored)      | plan → resuming/syncing      | —                      | —                                          | —         |
/// | handle(.unlock)               | — (plan `.none`)             | —                      | —                                          | —         |
/// | socketDidConnect(false)       | plan → syncing               | —                      | plan → syncing (or finish if debounced)    | —         |
/// | socketDidConnect(true)        | → resuming (await ack)       | —                      | → await ack (grace timer)                  | —         |
/// | socketDidResume(gap: false)   | —                            | —                      | finish (no pull)                           | —         |
/// | socketDidResume(gap: true)    | plan → syncing               | —                      | plan → syncing                             | —         |
/// | socketDidDisconnect           | —                            | —                      | awaiting ack → await outcome (timeout)     | —         |
/// | ack grace / outcome timeout   |                              |                        | treated as a fresh connect → syncing       |           |
/// | resync finished               |                              |                        |                                            | finish    |
/// | cancel()                      | → live (state reset)         | → live                 | → live                                     | → live    |
///
/// "finish" = phase `live`, `drainOutbox()` once, and `resumeID += 1` only when the recovery
/// started from a background trip. A cancelled run never finishes: it never bumps `resumeID`,
/// never drains and never leaves `syncing` behind.
@MainActor
@Observable
public final class SyncCoordinator {
    public enum Phase: Equatable, Sendable {
        case live
        case suspended
        case resuming
        case syncing
    }

    public private(set) var phase: Phase = .live
    /// Bumped once per completed recovery from the background, so views rebuild their scroll
    /// surface exactly once. A socket catch-up without a background trip leaves it alone.
    public private(set) var resumeID: Int = 0
    /// When the last resync finished; a cancelled resync does not count.
    public private(set) var lastResyncAt: Date?

    /// Weak: `AppStore` owns the coordinator, so a strong reference would be a cycle. `unowned`
    /// would trap if an in-flight task outlived the store; weak lets late tasks fall through.
    @ObservationIgnored private weak var transport: (any SyncTransport)?
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private let resumeAckGrace: Duration
    @ObservationIgnored private let socketOutcomeTimeout: Duration

    /// Went through the background since the last completed recovery.
    @ObservationIgnored private var wasSuspended = false
    /// What a `resuming` run is waiting for.
    @ObservationIgnored private var awaiting: Awaiting = .nothing
    /// Bumped by background / cancel; work and timers started under an older epoch are stale.
    @ObservationIgnored private var epoch = 0

    /// The plan step currently executing (reconnect, bootstrap or resync). New steps chain
    /// behind it, so at most one runs at a time.
    @ObservationIgnored private(set) var workTask: Task<Void, Never>?
    @ObservationIgnored private var workToken = 0
    /// The ack-grace or outcome timeout timer; at most one.
    @ObservationIgnored private(set) var timerTask: Task<Void, Never>?
    @ObservationIgnored private var timerToken = 0

    private enum Awaiting: Equatable {
        case nothing
        /// After `forceReconnect` / `completeBootstrap`: any socket outcome, bounded by `socketOutcomeTimeout`.
        case socketOutcome
        /// After `connected(resuming: true)`: the `ws_resume_ack`, bounded by `resumeAckGrace`.
        case resumeAck
    }

    private enum Work: Sendable {
        case forceReconnect
        case completeBootstrap
        case resync(Set<HCSyncDomain>)
    }

    public init(
        transport: any SyncTransport,
        now: @escaping () -> Date = { Date() },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        resumeAckGrace: Duration = .seconds(3),
        socketOutcomeTimeout: Duration = .seconds(10)
    ) {
        self.transport = transport
        self.now = now
        self.sleep = sleep
        self.resumeAckGrace = resumeAckGrace
        self.socketOutcomeTimeout = socketOutcomeTimeout
    }

    // MARK: - Entry points

    /// The aggregated scene phase went to background. Cancels whatever is in flight.
    public func sceneDidEnterBackground() {
        invalidateInFlight()
        phase = .suspended
        wasSuspended = true
    }

    /// Session ended (sign-out, identity change): stop everything and forget the history.
    public func cancel() {
        invalidateInFlight()
        phase = .live
        wasSuspended = false
        lastResyncAt = nil
    }

    /// Runs one trigger and waits for the step it started (a resync to finish, or the reconnect
    /// call to return; the socket outcome arrives later through the socket entry points).
    public func handle(_ trigger: HCReconnectTrigger) async {
        switch trigger {
        case .socketConnected:
            socketDidConnect(resuming: false)
        case let .socketResumed(gap):
            socketDidResume(gap: gap)
        case .foreground, .networkRestored, .unlock:
            evaluate(trigger)
        }
        await waitForIdle()
    }

    public func socketDidConnect(resuming: Bool) {
        switch phase {
        case .suspended, .syncing:
            return
        case .live, .resuming:
            if resuming {
                // Old servers never send `ws_resume_ack`; give it a grace period, then treat
                // the connection as fresh.
                phase = .resuming
                awaiting = .resumeAck
                armTimer(resumeAckGrace)
            } else {
                resolveOutcome(.socketConnected)
            }
        }
    }

    public func socketDidResume(gap: Bool) {
        switch phase {
        case .suspended, .syncing:
            return
        case .live:
            if gap { resolveOutcome(.socketResumed(gap: true)) }
        case .resuming:
            resolveOutcome(.socketResumed(gap: gap))
        }
    }

    public func socketDidDisconnect() {
        // Lost the socket before the resume ack: wait for the next outcome, bounded as after a
        // reconnect. Everywhere else the socket's own retry loop reports the next outcome.
        guard phase == .resuming, awaiting == .resumeAck else { return }
        awaiting = .socketOutcome
        armTimer(socketOutcomeTimeout)
    }

    /// Waits until no plan step is executing. Does not wait for a pending timer.
    func waitForIdle() async {
        while let task = workTask {
            await task.value
            if workTask == task { break }
        }
    }

    // MARK: - Decisions

    private func evaluate(_ trigger: HCReconnectTrigger) {
        guard let transport else { return }
        switch phase {
        case .resuming, .syncing:
            // A run is already in progress; it covers this trigger.
            return
        case .suspended:
            // Background work is not ours to start; only coming back resumes.
            guard trigger == .foreground else { return }
        case .live:
            break
        }
        switch HCReconnectPlan.action(for: trigger, in: context(transport)) {
        case .none:
            if phase == .suspended {
                // Back in the foreground with nothing to recover (signed out, or debounced).
                phase = .live
                wasSuspended = false
            }
        case .completeBootstrap:
            startReconnect(.completeBootstrap)
        case .forceReconnect:
            startReconnect(.forceReconnect)
        case let .resync(domains):
            startResync(domains)
        }
    }

    /// A socket outcome (or a timer standing in for one) decides whether to pull.
    private func resolveOutcome(_ trigger: HCReconnectTrigger) {
        cancelTimer()
        awaiting = .nothing
        guard let transport else {
            if phase == .resuming { phase = .live }
            return
        }
        switch HCReconnectPlan.action(for: trigger, in: context(transport)) {
        case let .resync(domains):
            startResync(domains)
        case .none, .completeBootstrap, .forceReconnect:
            // Nothing to pull (resumed without a gap, or debounced): the run, if any, is done.
            if phase == .resuming { finishRun() }
        }
    }

    private func context(_ transport: any SyncTransport) -> HCReconnectContext {
        HCReconnectContext(
            isSignedIn: transport.isSignedIn,
            socket: transport.socketState,
            liveBootstrapPending: transport.liveBootstrapPending,
            wasSuspended: wasSuspended,
            lastResyncAt: lastResyncAt,
            now: now()
        )
    }

    // MARK: - Runs

    private func startReconnect(_ work: Work) {
        // Enter `resuming` before the call: the outcome may arrive while it is still awaiting.
        phase = .resuming
        awaiting = .socketOutcome
        armTimer(socketOutcomeTimeout)
        enqueue(work)
    }

    private func startResync(_ domains: Set<HCSyncDomain>) {
        cancelTimer()
        awaiting = .nothing
        phase = .syncing
        enqueue(.resync(domains))
    }

    private func finishRun() {
        cancelTimer()
        awaiting = .nothing
        phase = .live
        if wasSuspended {
            wasSuspended = false
            resumeID += 1
        }
        transport?.drainOutbox()
    }

    /// The run could not get anywhere (bootstrap failed). Stay interactive on the cache; keep
    /// `wasSuspended` so the next foreground or network change retries the recovery.
    private func abandonRun() {
        cancelTimer()
        awaiting = .nothing
        phase = .live
    }

    private func reconnectCallDidReturn(bootstrap: Bool) {
        guard phase == .resuming, awaiting == .socketOutcome, let transport else { return }
        if bootstrap, transport.liveBootstrapPending {
            abandonRun()
            return
        }
        if transport.socketState == .unavailable {
            // No socket will report back; pull now instead of waiting for the timeout.
            resolveOutcome(.socketConnected)
        }
    }

    private func enqueue(_ work: Work) {
        let previous = workTask
        workToken &+= 1
        let token = workToken
        let epoch = self.epoch
        workTask = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            await self.perform(work, epoch: epoch)
            self.workDidFinish(token)
        }
    }

    private func workDidFinish(_ token: Int) {
        if workToken == token { workTask = nil }
    }

    private func isCurrent(_ epoch: Int) -> Bool {
        self.epoch == epoch && !Task.isCancelled
    }

    private func perform(_ work: Work, epoch: Int) async {
        guard isCurrent(epoch), let transport else { return }
        switch work {
        case .forceReconnect:
            await transport.forceReconnect()
            guard isCurrent(epoch) else { return }
            reconnectCallDidReturn(bootstrap: false)
        case .completeBootstrap:
            await transport.completeBootstrap()
            guard isCurrent(epoch) else { return }
            reconnectCallDidReturn(bootstrap: true)
        case let .resync(domains):
            let keys = transport.visibleSessionKeys
            await withTaskGroup(of: Void.self) { group in
                for domain in HCSyncDomain.allCases where domains.contains(domain) {
                    group.addTask { [weak self] in
                        await self?.pull(domain, visibleKeys: keys)
                    }
                }
            }
            // Cancelled (background / session end): leave the phase to whoever cancelled us.
            guard isCurrent(epoch), phase == .syncing else { return }
            lastResyncAt = now()
            finishRun()
        }
    }

    private func pull(_ domain: HCSyncDomain, visibleKeys: Set<String>) async {
        await transport?.pull(domain, sessionKeys: domain == .inbox ? [] : visibleKeys)
    }

    // MARK: - Timers and cancellation

    private func armTimer(_ duration: Duration) {
        timerTask?.cancel()
        timerToken &+= 1
        let token = timerToken
        let epoch = self.epoch
        let sleep = self.sleep
        timerTask = Task { @MainActor [weak self] in
            do {
                try await sleep(duration)
            } catch {
                return
            }
            guard !Task.isCancelled, let self, self.epoch == epoch, self.timerToken == token else { return }
            self.timerTask = nil
            self.timerDidFire()
        }
    }

    private func cancelTimer() {
        timerToken &+= 1
        timerTask?.cancel()
        timerTask = nil
    }

    private func timerDidFire() {
        guard phase == .resuming, awaiting != .nothing else { return }
        // No ack within the grace, or no outcome at all after a reconnect (HTTP may still
        // work): pull as after a fresh connection.
        resolveOutcome(.socketConnected)
    }

    private func invalidateInFlight() {
        epoch &+= 1
        cancelTimer()
        workTask?.cancel()
        workTask = nil
        awaiting = .nothing
    }
}
