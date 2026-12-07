import Foundation

/// What woke the sync path up. Scene-phase triggers are already aggregated across windows by the
/// caller: `.foreground` means the app as a whole came back from the background.
public enum HCReconnectTrigger: Equatable, Sendable {
    /// The aggregated scene phase went background → active.
    case foreground
    /// The network path became satisfied again.
    case networkRestored
    /// The socket opened a fresh connection (no server-side resume of the previous stream).
    case socketConnected
    /// The socket resumed the previous stream. `gap` means the server could not replay
    /// everything that was missed, so the client has to pull.
    case socketResumed(gap: Bool)
    /// App Lock was unlocked. Unlocking is not a resume (R0 2.10).
    case unlock
}

public enum HCReconnectSocketState: Equatable, Sendable {
    case connected
    case connecting
    case disconnected
    /// Demo mode and tests run without a socket; the plan then pulls directly.
    case unavailable
}

/// The data a catch-up resync refreshes. Message-scoped domains apply to the sessions visible
/// in any window, not just the owner's selection.
public enum HCSyncDomain: String, CaseIterable, Hashable, Sendable {
    case inbox
    case messages
    case followUps
    case contextUsage
}

public struct HCReconnectContext: Equatable, Sendable {
    public var isSignedIn: Bool
    public var socket: HCReconnectSocketState
    /// A cold start painted the cache offline and still owes `me()` + socket bootstrap.
    public var liveBootstrapPending: Bool
    /// The app went through the background since the last resume completed. An
    /// inactive → active bounce (banner, Control Centre) leaves this false (R0 2.3).
    public var wasSuspended: Bool
    public var lastResyncAt: Date?
    public var now: Date

    public init(
        isSignedIn: Bool,
        socket: HCReconnectSocketState,
        liveBootstrapPending: Bool = false,
        wasSuspended: Bool = false,
        lastResyncAt: Date? = nil,
        now: Date
    ) {
        self.isSignedIn = isSignedIn
        self.socket = socket
        self.liveBootstrapPending = liveBootstrapPending
        self.wasSuspended = wasSuspended
        self.lastResyncAt = lastResyncAt
        self.now = now
    }
}

public enum HCReconnectAction: Equatable, Sendable {
    case none
    /// Finish the deferred live bootstrap; it connects the socket, whose outcome plans the pull.
    case completeBootstrap
    /// Reconnect the socket and let its outcome (`socketConnected` / `socketResumed`) decide.
    case forceReconnect
    case resync(Set<HCSyncDomain>)
}

/// Decides what one resume trigger does. Pure: no clocks, no I/O.
///
/// One foreground trip yields at most one resync: the foreground trigger only reconnects, and
/// the socket outcome decides whether anything is pulled. A resumed stream without a gap pulls
/// nothing; a gap or a fresh connection pulls every domain once.
public enum HCReconnectPlan {
    /// Two resync-worthy events closer together than this collapse into the first one
    /// (for example a fresh connect immediately followed by a gap resume).
    public static let resyncDebounce: TimeInterval = 2

    public static func action(for trigger: HCReconnectTrigger, in context: HCReconnectContext) -> HCReconnectAction {
        guard context.isSignedIn else { return .none }
        switch trigger {
        case .unlock:
            return .none
        case .foreground:
            guard context.wasSuspended else { return .none }
            if context.liveBootstrapPending { return .completeBootstrap }
            return reconnectOrPull(context)
        case .networkRestored:
            if context.liveBootstrapPending { return .completeBootstrap }
            switch context.socket {
            case .connected, .connecting:
                return .none
            case .disconnected, .unavailable:
                return reconnectOrPull(context)
            }
        case .socketConnected, .socketResumed(gap: true):
            return debouncedResync(context)
        case .socketResumed(gap: false):
            return .none
        }
    }

    private static func reconnectOrPull(_ context: HCReconnectContext) -> HCReconnectAction {
        context.socket == .unavailable ? debouncedResync(context) : .forceReconnect
    }

    private static func debouncedResync(_ context: HCReconnectContext) -> HCReconnectAction {
        if let last = context.lastResyncAt, context.now.timeIntervalSince(last) < resyncDebounce, context.now >= last {
            return .none
        }
        return .resync(Set(HCSyncDomain.allCases))
    }
}
