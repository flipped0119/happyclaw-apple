import Foundation

/// A SwiftUI-free mirror of `ScenePhase`, so the aggregation rules stay testable in Core.
public enum HCScenePhase: Equatable, Sendable {
    case active
    case inactive
    case background
}

public enum HCAppPhaseTransition: Equatable, Sendable {
    /// Every scene reached the background (or the last scene went away).
    case suspended
    /// The first scene became active after a suspension.
    case resumed
}

/// Folds per-scene phases into one app-level phase.
///
/// The app is suspended only when every scene is in the background, and it resumes only
/// when a scene becomes active after that. An inactive ↔ active bounce (Control Centre, a
/// notification banner, the Face ID sheet) never produces a transition, and neither does
/// one window of several going to the background.
public struct HCAppPhaseAggregator: Equatable, Sendable {
    private var phases: [UUID: HCScenePhase] = [:]
    public private(set) var isSuspended = false

    public init() {}

    public var sceneCount: Int { phases.count }

    @discardableResult
    public mutating func update(scene: UUID, phase: HCScenePhase) -> HCAppPhaseTransition? {
        phases[scene] = phase
        return evaluate()
    }

    @discardableResult
    public mutating func remove(scene: UUID) -> HCAppPhaseTransition? {
        guard phases.removeValue(forKey: scene) != nil else { return nil }
        return evaluate()
    }

    private mutating func evaluate() -> HCAppPhaseTransition? {
        if phases.values.allSatisfy({ $0 == .background }) {
            guard !isSuspended else { return nil }
            isSuspended = true
            return .suspended
        }
        if isSuspended, phases.values.contains(.active) {
            isSuspended = false
            return .resumed
        }
        return nil
    }
}
