import Foundation

/// Cross-feature navigation contract owned by `HappyClawSession` (RFC-0001 N2 / #110).
///
/// Feature targets must not import each other directly (for example, `SessionsFeature`
/// never imports `ChatFeature`). Instead, a feature requests a destination through
/// `FeatureRouter` (e.g. `makeChat(sessionKey:)`) and the platform Shell provides the
/// concrete destination type. Keeping `ChatDestination` abstract via an associated type
/// preserves `HappyClawSession`'s UI-framework-free boundary.
@MainActor
public protocol FeatureRouter: Sendable {
    associatedtype ChatDestination

    /// Produces the chat destination for a canonical session key (`SessionAddress.runtimeJid`).
    func makeChat(sessionKey: String) -> ChatDestination
}

/// Type-erased `FeatureRouter` wrapper so features and shells can hold or pass a router
/// without exposing a concrete shell router type.
@MainActor
public final class AnyFeatureRouter<ChatDestination>: FeatureRouter {
    private let _makeChat: @MainActor (String) -> ChatDestination

    public init<Router: FeatureRouter>(_ router: Router) where Router.ChatDestination == ChatDestination {
        self._makeChat = { sessionKey in
            router.makeChat(sessionKey: sessionKey)
        }
    }

    public init(makeChat: @escaping @MainActor (String) -> ChatDestination) {
        self._makeChat = makeChat
    }

    public func makeChat(sessionKey: String) -> ChatDestination {
        _makeChat(sessionKey)
    }
}
