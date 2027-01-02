import Foundation
import HappyClawDiagnostics

@MainActor
extension AppEnvironment {
    /// Drives `HCLaunchGuard` from process-wide aggregated scene phases (`sceneRegistry`),
    /// preventing backgrounding a single secondary window from prematurely settling launch while
    /// another window remains active.
    func syncLaunchGuardWithProcessPhase() {
        let hasActiveScene = sceneRegistry.scenes.values.contains { $0.phase == .active }
        if hasActiveScene {
            launchGuard.sceneDidBecomeActive()
        } else if sceneRegistry.isAppSuspended {
            launchGuard.sceneDidLeaveForeground(toBackground: true)
        } else if !sceneRegistry.scenes.isEmpty {
            launchGuard.sceneDidLeaveForeground(toBackground: false)
        }
    }
}
