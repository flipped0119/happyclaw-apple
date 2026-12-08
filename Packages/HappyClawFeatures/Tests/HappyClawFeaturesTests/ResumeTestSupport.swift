import Foundation
import HappyClawCore
@testable import HappyClawFeatures

@MainActor
extension AppStore {
    /// One background trip through the shared resume controller, reported the way
    /// `HappyClawSceneView` reports it (this store standing in for one scene). Returns without
    /// waiting for the work the trip started.
    func backgroundTrip() {
        resume.update(scene: windowID, phase: .active, window: self)
        resume.update(scene: windowID, phase: .background, window: self)
        resume.update(scene: windowID, phase: .active, window: self)
    }

    /// `backgroundTrip()`, then waits for the resync it started (if any).
    func simulateBackgroundTrip() async {
        backgroundTrip()
        await resume.resyncTask?.value
    }
}
