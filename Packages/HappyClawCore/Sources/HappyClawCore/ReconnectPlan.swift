import Foundation

/// What woke the sync path up. Scene-phase triggers are aggregated across windows by the
/// caller (`HCAppPhaseAggregator`): `.foreground` means the app as a whole came back from
/// the background, never an inactive → active bounce.
public enum HCReconnectTrigger: Equatable, Sendable {
    /// The aggregated scene phase went background → active.
    case foreground
    /// The network path became satisfied again.
    case networkRestored
    /// The path stayed satisfied but moved to another interface (Wi-Fi ⇄ cellular, a VPN coming up).
    /// A socket that looks connected is bound to the old interface and may be dead without knowing it.
    case networkInterfaceChanged
    /// The socket finished its handshake. `resuming` is true when the connect asked the
    /// server to replay from an `afterSeq` cursor; the server's `ws_resume_ack` then decides
    /// whether anything has to be pulled.
    case socketConnected(resuming: Bool)
    /// The server acknowledged a resume. `gap` means it could not replay everything that
    /// was missed (buffer eviction, restart, a new stream), so the client has to pull.
    case socketResumed(gap: Bool)
    /// A resuming connect got no `ws_resume_ack` within `HCReconnectPlan.resumeAckGrace`
    /// (an older server). The replay cannot be trusted, so the client pulls once.
    case resumeAckTimeout
    /// The event router saw a sequence jump or stream change on a live connection (or a gap
    /// ack). Unlike `.socketResumed`, this is not tied to a handshake: the router is already
    /// buffering live frames and only a resync can drain it, so it always pulls.
    case sequenceGap
    /// A foreground liveness probe confirmed the existing socket is still alive without cycling
    /// it. Performs a single debounced silent catch-up pull so rebuilt scenes or non-WS away
    /// messages reconcile without disconnecting or flashing reconnect UI.
    case socketProbeAlive
    /// App Lock was unlocked. Unlocking is not a resume; it never syncs.
    case unlock
}

public enum HCReconnectSocketState: Equatable, Sendable {
    case connected
    /// A handshake is in flight; its outcome arrives as `.socketConnected`.
    case connecting
    /// Waiting out a reconnect backoff.
    case backoff
    case disconnected
    /// No socket at all (demo mode, tests); the plan then pulls directly.
    case unavailable
}

/// The data a catch-up resync refreshes. Message-scoped domains apply to every session
/// visible in any window; `workspaces` and `sessions` refresh the sidebar directory (S6).
public enum HCSyncDomain: String, CaseIterable, Hashable, Sendable {
    case workspaces
    case sessions
    case inbox
    case messages
    case followUps
    case contextUsage
    case outbox

    public static let all: Set<HCSyncDomain> = Set(allCases)
}

public struct HCReconnectContext: Equatable, Sendable {
    public var isSignedIn: Bool
    public var socket: HCReconnectSocketState
    /// A cold start painted the cache offline and still owes `me()` + socket bootstrap.
    public var liveBootstrapPending: Bool
    /// The app went through the background since the last foreground was handled.
    public var wasSuspended: Bool
    /// A resuming connect is waiting for its `ws_resume_ack`.
    public var awaitingResumeAck: Bool
    public var lastResyncAt: Date?
    public var now: Date

    public init(
        isSignedIn: Bool,
        socket: HCReconnectSocketState,
        liveBootstrapPending: Bool = false,
        wasSuspended: Bool = false,
        awaitingResumeAck: Bool = false,
        lastResyncAt: Date? = nil,
        now: Date
    ) {
        self.isSignedIn = isSignedIn
        self.socket = socket
        self.liveBootstrapPending = liveBootstrapPending
        self.wasSuspended = wasSuspended
        self.awaitingResumeAck = awaitingResumeAck
        self.lastResyncAt = lastResyncAt
        self.now = now
    }
}

public enum HCReconnectAction: Equatable, Sendable {
    /// Finish the deferred live bootstrap; it connects the socket, whose outcome plans the pull.
    case completeBootstrap
    /// Verify a connected socket with a quick ping; only cycle it if half-open or dead.
    case probeSocket
    /// Cut any reconnect backoff and (re)connect now; the handshake outcome decides the pull.
    case resumeSocket
    /// Start the `resumeAckGrace` timer for a resuming connect.
    case armResumeAckTimer
    case cancelResumeAckTimer
    /// One coalesced pull of these domains for every visible session.
    case resync(Set<HCSyncDomain>)
}

/// Decides what one resume trigger does. Pure: the clock is part of the context.
///
/// One foreground trip yields at most one resync. The foreground trigger only reconnects;
/// the handshake decides the rest:
/// - fresh connect (no `afterSeq` sent): one resync;
/// - resumed, ack `gap:false`: nothing;
/// - resumed, ack `gap:true` (including a regressed `latestSeq` or a changed `streamId`,
///   both reported by the socket as a gap): one resync;
/// - resumed, no ack within `resumeAckGrace` (older server): one resync.
public enum HCReconnectPlan {
    /// Speculative resyncs (foreground or network restored without a socket) closer
    /// together than this collapse into the first one. Resyncs backed by handshake
    /// evidence (fresh connect, gap, missing ack) are never suppressed: skipping them could
    /// lose frames that the socket will never replay.
    public static let resyncDebounce: TimeInterval = 2
    /// How long a resuming connect waits for `ws_resume_ack` before assuming an older
    /// server and pulling once.
    public static let resumeAckGrace: TimeInterval = 3

    public static func actions(
        for trigger: HCReconnectTrigger,
        in context: HCReconnectContext
    ) -> [HCReconnectAction] {
        guard context.isSignedIn else { return [] }

        switch trigger {
        case .unlock:
            return []

        case .foreground:
            guard context.wasSuspended else { return [] }
            if context.liveBootstrapPending { return [.completeBootstrap] }
            switch context.socket {
            case .connected:
                // Probe with a quick ping first so brief app switches never tear down a healthy
                // socket or flash "正在重新连接…"; half-open sockets still cycle on ping failure.
                return [.probeSocket]
            case .backoff, .disconnected:
                return [.resumeSocket]
            case .connecting:
                return []
            case .unavailable:
                return speculativeResync(in: context)
            }

        case .networkRestored:
            if context.liveBootstrapPending { return [.completeBootstrap] }
            switch context.socket {
            case .backoff, .disconnected:
                return [.resumeSocket]
            case .unavailable:
                return speculativeResync(in: context)
            case .connected, .connecting:
                return []
            }

        case .networkInterfaceChanged:
            if context.liveBootstrapPending { return [.completeBootstrap] }
            switch context.socket {
            case .connected, .backoff, .disconnected:
                // The resume handshake decides whether anything has to be pulled.
                return [.resumeSocket]
            case .connecting:
                return []
            case .unavailable:
                return speculativeResync(in: context)
            }

        case let .socketConnected(resuming):
            if resuming { return [.armResumeAckTimer] }
            var actions: [HCReconnectAction] = []
            if context.awaitingResumeAck { actions.append(.cancelResumeAckTimer) }
            actions.append(.resync(HCSyncDomain.all))
            return actions

        case let .socketResumed(gap):
            // An ack on a fresh connect, or one arriving after the grace timer already
            // pulled, adds nothing.
            guard context.awaitingResumeAck else { return [] }
            return gap ? [.cancelResumeAckTimer, .resync(HCSyncDomain.all)] : [.cancelResumeAckTimer]

        case .resumeAckTimeout:
            guard context.awaitingResumeAck else { return [] }
            return [.resync(HCSyncDomain.all)]

        case .socketProbeAlive:
            return speculativeResync(in: context)

        case .sequenceGap:
            // Never debounced or gated on the handshake: skipping it would leave the router
            // buffering live frames with nothing to drain them.
            if context.awaitingResumeAck { return [.cancelResumeAckTimer, .resync(HCSyncDomain.all)] }
            return [.resync(HCSyncDomain.all)]
        }
    }

    private static func speculativeResync(in context: HCReconnectContext) -> [HCReconnectAction] {
        if let last = context.lastResyncAt {
            let elapsed = context.now.timeIntervalSince(last)
            // A clock that went backwards (elapsed < 0) never suppresses a pull.
            if elapsed >= 0, elapsed < resyncDebounce { return [] }
        }
        return [.resync(HCSyncDomain.all)]
    }
}
