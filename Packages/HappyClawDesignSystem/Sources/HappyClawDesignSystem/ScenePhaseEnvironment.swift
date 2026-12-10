import SwiftUI
import HappyClawCore

private struct HCObservedScenePhaseKey: EnvironmentKey {
    static let defaultValue: HCScenePhase = .active
}

public extension EnvironmentValues {
    /// Current window's scene phase propagated from the single `@Environment(\.scenePhase)`
    /// observer in `Apps/Shared/HappyClawSceneView.swift` (RFC-0001 Amendment 2 §6.2).
    /// Lives in the design system so ambient animations can gate on it without a second observer.
    var hcScenePhase: HCScenePhase {
        get { self[HCObservedScenePhaseKey.self] }
        set { self[HCObservedScenePhaseKey.self] = newValue }
    }
}
