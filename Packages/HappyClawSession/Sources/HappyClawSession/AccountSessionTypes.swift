import Foundation
import HappyClawCore
import HappyClawKit

/// Unique identity for a single `AccountSession` instance (RFC-0001 §3.2 / #82).
///
/// Every sign-in or account switch (including A → B → A) creates a brand-new `AccountSessionID`.
/// Root SwiftUI subtrees bind `.id(session.id)` so old view hierarchies tear down cleanly.
public struct AccountSessionID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: UUID

    public init(_ rawValue: UUID = UUID()) {
        self.rawValue = rawValue
    }

    public var description: String { rawValue.uuidString }
}

/// Lifecycle phase of an `AccountSession` (RFC-0001 Amendment 1 §3 / 6.10).
public enum AccountSessionState: Equatable, Sendable {
    /// Synchronously created at cold launch from cached credentials/snapshot before live server validation.
    case restoring
    /// Validated against the server or entered via interactive login / Demo transport.
    case live
    /// Saved credentials exist but are inaccessible while locked; never treated as signed-out.
    case locked
    /// `close(reason:)` is cancelling tasks, closing transports, and finalizing local storage.
    case closing
    /// Fully torn down; no further tasks or writes are accepted.
    case closed
}

/// Reason why an `AccountSession` is closing (RFC-0001 Amendment 1 §5.2 / #82).
public enum AccountCloseReason: Equatable, Sendable {
    /// Explicit user sign-out: clears credentials, sensitive caches, read anchors, and account directory.
    case signOut(forceDiscardOutbox: Bool = false)
    /// Switching to another account or server: closes live connections while preserving local directories,
    /// outbox entries, drafts, and read anchors so switching back is lossless.
    case switchAccount
    /// Authentication expired (HTTP 401): clears credentials while preserving local directory, outbox,
    /// drafts, and read anchors so re-authenticating the same account resumes sending cleanly.
    case expired
    /// Aborting an in-progress authentication/restore before becoming live.
    case cancelled

    /// Corresponding `LocalStore.end(_:)` transition for `#113` SQLite directory lifecycle.
    public var localStoreEndReason: SessionEndReason? {
        switch self {
        case let .signOut(forceDiscardOutbox):
            return .signOut(forceDiscardOutbox: forceDiscardOutbox)
        case .switchAccount:
            return .switchAccount
        case .expired:
            return .expired
        case .cancelled:
            return nil
        }
    }

    /// Whether stored Keychain / extension credentials must be cleared on close.
    public var clearsCredentials: Bool {
        switch self {
        case .signOut, .expired:
            return true
        case .switchAccount, .cancelled:
            return false
        }
    }

    /// Whether durable outbox items should be cleared on close (only explicit sign-out).
    public var clearsOutbox: Bool {
        switch self {
        case .signOut:
            return true
        case .switchAccount, .expired, .cancelled:
            return false
        }
    }

    /// Whether per-identity read anchors persisted on disk should be deleted on close.
    public var clearsReadAnchors: Bool {
        switch self {
        case .signOut:
            return true
        case .switchAccount, .expired, .cancelled:
            return false
        }
    }

    /// Whether the server session should be logged out and APNs tokens unregistered.
    public var revokesServerSession: Bool {
        switch self {
        case .signOut, .switchAccount:
            return true
        case .expired, .cancelled:
            return false
        }
    }
}

/// Immutable descriptor of an `AccountSession` at a point in time.
public struct AccountSessionDescriptor: Equatable, Sendable {
    public let id: AccountSessionID
    public let identity: AccountIdentityKey?
    public let serverURL: String
    public let username: String?
    public let isEphemeral: Bool

    public init(
        id: AccountSessionID,
        identity: AccountIdentityKey? = nil,
        serverURL: String = "",
        username: String? = nil,
        isEphemeral: Bool = false
    ) {
        self.id = id
        self.identity = identity
        self.serverURL = serverURL
        self.username = username
        self.isEphemeral = isEphemeral
    }
}

// MARK: - Next-Baton Mount Points (#111 / #80 / #113 / #98)

/// Mount point on `AccountSession` for the single-writer `EventRouter` (`#111`).
@MainActor
public protocol AccountSessionEventRouterHook: AnyObject {
    func stop() async
}

/// Mount point on `AccountSession` for the unified `SyncCoordinator` (`#80`).
@MainActor
public protocol AccountSessionSyncCoordinatorHook: AnyObject {
    func handleAppPhaseTransition(_ transition: HCAppPhaseTransition, visibleSessionKeys: Set<String>)
    func stop() async
}

/// Mount point on `AccountSession` for account-scoped Auth & AppLock coordination (`#98`).
@MainActor
public protocol AccountSessionAuthControllerHook: AnyObject {
    func stop() async
}
