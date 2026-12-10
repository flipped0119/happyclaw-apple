import HappyClawKit
@testable import HappyClawFeatures

extension AppStore {
    /// Routes a live socket event and waits until EventRouter has committed it to
    /// LocalStore and projected it, so assertions observe the post-commit state.
    func handleSocketEventCommitted(_ event: HappyClawSocketEvent) async {
        handleSocketEvent(event)
        await activeEventRouter.drainPendingWrites()
    }
}
