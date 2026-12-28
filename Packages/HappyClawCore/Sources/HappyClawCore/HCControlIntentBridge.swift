import Foundation

/// Errors thrown by `HCControlIntentBridge` when a ControlWidget or App Intent
/// attempts to dispatch a route without an active host-app handler.
public enum HCControlIntentError: Error, Equatable, Sendable, LocalizedError {
    case hostAppDispatcherUnavailable

    public var errorDescription: String? {
        switch self {
        case .hostAppDispatcherUnavailable:
            return "HappyClaw 主应用路由处理器尚未就绪，请打开应用后重试。"
        }
    }
}

/// Provenance and short-lived authorization metadata attached to a system route.
///
/// External deep links (`.externalURL`) may navigate or prepare drafts, but must never
/// auto-activate sensitive hardware such as microphone recording. Only an unexpired
/// `.trustedAppIntent` trigger scoped to the active account session may auto-start voice input.
public struct HCSystemRouteTrigger: Equatable, Sendable {
    public enum Source: String, Equatable, Sendable, Codable {
        case externalURL
        case trustedAppIntent
    }

    public static let defaultTrustedTTL: TimeInterval = 15

    public let source: Source
    public let expiresAt: Date
    public let sessionUUID: UUID?

    public init(
        source: Source,
        expiresAt: Date,
        sessionUUID: UUID? = nil
    ) {
        self.source = source
        self.expiresAt = expiresAt
        self.sessionUUID = sessionUUID
    }

    public static func trustedAppIntent(
        now: Date = Date(),
        ttl: TimeInterval = defaultTrustedTTL,
        sessionUUID: UUID? = nil
    ) -> Self {
        let clampedTTL = max(0, ttl)
        return Self(
            source: .trustedAppIntent,
            expiresAt: Date(timeIntervalSinceReferenceDate: now.timeIntervalSinceReferenceDate + clampedTTL),
            sessionUUID: sessionUUID
        )
    }

    public static func externalURL(
        now: Date = Date(),
        ttl: TimeInterval = defaultTrustedTTL,
        sessionUUID: UUID? = nil
    ) -> Self {
        let clampedTTL = max(0, ttl)
        return Self(
            source: .externalURL,
            expiresAt: Date(timeIntervalSinceReferenceDate: now.timeIntervalSinceReferenceDate + clampedTTL),
            sessionUUID: sessionUUID
        )
    }

    /// Returns `true` once `now` reaches or passes `expiresAt`.
    public func isExpired(at now: Date) -> Bool {
        now.timeIntervalSinceReferenceDate >= expiresAt.timeIntervalSinceReferenceDate
    }

    /// Returns `true` while `now` is strictly before `expiresAt`.
    public func isValid(at now: Date) -> Bool {
        !isExpired(at: now)
    }

    /// Returns `true` when this trigger is either unbound (`sessionUUID == nil`)
    /// or explicitly bound to `candidateSessionUUID`.
    public func matchesSession(_ candidateSessionUUID: UUID?) -> Bool {
        guard let sessionUUID else { return true }
        return candidateSessionUUID == sessionUUID
    }

    /// Returns `true` only when this trigger is an unexpired `.trustedAppIntent`
    /// matching `candidateSessionUUID` (or unbound).
    public func allowsAutoVoiceActivation(
        at now: Date,
        sessionUUID candidateSessionUUID: UUID? = nil
    ) -> Bool {
        source == .trustedAppIntent
            && !isExpired(at: now)
            && matchesSession(candidateSessionUUID)
    }

    /// Returns a copy bound to `targetSessionUUID` if this trigger is currently unbound;
    /// preserves any existing binding untouched.
    public func binding(to targetSessionUUID: UUID?) -> Self {
        guard sessionUUID == nil, let targetSessionUUID else { return self }
        return Self(source: source, expiresAt: expiresAt, sessionUUID: targetSessionUUID)
    }
}

/// Process-local main-actor bridge allowing shared App Intents (compiled into both
/// the host iOS app and the Widgets extension) to forward foreground actions into
/// `AppEnvironment` without coupling extensions to `HappyClawFeatures`.
@MainActor
public final class HCControlIntentBridge {
    public typealias Dispatcher = @MainActor (HCSystemRoute, HCSystemRouteTrigger) async throws -> Void

    public static let shared = HCControlIntentBridge()

    private var dispatcher: Dispatcher?
    private var registrationToken: UUID?

    public init() {}

    public var isDispatcherRegistered: Bool {
        dispatcher != nil
    }

    /// Registers the active host-app route dispatcher and returns an opaque token
    /// that can later be passed to `unregisterDispatcher(token:)`.
    @discardableResult
    public func registerDispatcher(_ dispatcher: @escaping Dispatcher) -> UUID {
        let token = UUID()
        self.dispatcher = dispatcher
        self.registrationToken = token
        return token
    }

    /// Unregisters the dispatcher. When `token` is non-nil, only clears the dispatcher
    /// if the active registration matches `token`; when `nil`, clears unconditionally.
    public func unregisterDispatcher(token: UUID? = nil) {
        if let token, registrationToken != token {
            return
        }
        dispatcher = nil
        registrationToken = nil
    }

    /// Forwards `route` and `trigger` to the registered host-app dispatcher,
    /// throwing `HCControlIntentError.hostAppDispatcherUnavailable` if unregistered.
    public func dispatch(
        route: HCSystemRoute,
        trigger: HCSystemRouteTrigger
    ) async throws {
        guard let dispatcher else {
            throw HCControlIntentError.hostAppDispatcherUnavailable
        }
        try await dispatcher(route, trigger)
    }

    // MARK: - Shared Convenience API

    public static var isDispatcherRegistered: Bool {
        shared.isDispatcherRegistered
    }

    @discardableResult
    public static func registerDispatcher(_ dispatcher: @escaping Dispatcher) -> UUID {
        shared.registerDispatcher(dispatcher)
    }

    public static func unregisterDispatcher(token: UUID? = nil) {
        shared.unregisterDispatcher(token: token)
    }

    public static func dispatch(
        route: HCSystemRoute,
        trigger: HCSystemRouteTrigger
    ) async throws {
        try await shared.dispatch(route: route, trigger: trigger)
    }
}
