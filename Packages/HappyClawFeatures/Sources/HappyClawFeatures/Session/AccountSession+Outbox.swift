@MainActor
extension AccountSession {
    /// Created on demand. Queue state and tasks live in `store.sharedData`, so standalone
    /// AppStore tests can use the same coordinator without creating an AccountSession.
    public var outboxCoordinator: ChatOutboxCoordinator {
        ChatOutboxCoordinator(store: store)
    }
}
