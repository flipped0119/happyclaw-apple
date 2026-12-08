import Foundation
import Observation
import HappyClawCore

/// Unique identity for one window / SwiftUI scene (`#140`).
public struct SceneID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: UUID

    public init(_ rawValue: UUID = UUID()) {
        self.rawValue = rawValue
    }

    public var description: String { rawValue.uuidString }
}

/// Snapshot of one registered scene tracked by `SceneRegistry` (RFC-0001 Amendment 2 §4.1).
public struct SceneRegistration: Equatable, Sendable, Identifiable {
    public let id: SceneID
    public var phase: HCScenePhase
    public var visibleSessionKey: String?
    public var lastActivatedAt: Date?
    /// `true` for main chat/workbench scenes; `false` for auxiliary windows such as macOS Settings (`⌘,`).
    public var isMainWindow: Bool

    public init(
        id: SceneID,
        phase: HCScenePhase = .inactive,
        visibleSessionKey: String? = nil,
        lastActivatedAt: Date? = nil,
        isMainWindow: Bool = true
    ) {
        self.id = id
        self.phase = phase
        self.visibleSessionKey = visibleSessionKey
        self.lastActivatedAt = lastActivatedAt
        self.isMainWindow = isMainWindow
    }
}

/// Deterministic target-window resolution for notification taps, App Intents, and deep links
/// (RFC-0001 Amendment 2 §4.3).
public enum SceneRouteResolution: Equatable, Sendable {
    /// Priority 1: an active main window already displaying the target session.
    case existingSessionScene(SceneID)
    /// Priority 2: the most recently activated active main window.
    case mostRecentlyActiveScene(SceneID)
    /// Priority 3: no active main window exists; defer routing until a main window becomes active.
    case deferUntilActive

    public var targetSceneID: SceneID? {
        switch self {
        case let .existingSessionScene(id), let .mostRecentlyActiveScene(id):
            return id
        case .deferUntilActive:
            return nil
        }
    }
}

/// Process-level registry of live scenes (`#140`, RFC-0001 Amendment 2 §4.1–§4.3).
///
/// Responsibilities:
/// 1. Aggregates per-scene `HCScenePhase` into app-level `HCAppPhaseTransition` via `HCAppPhaseAggregator`
///    (only suspended when every scene is `.background`; only resumed on the first `.active` after suspension;
///    `inactive → active` never triggers resume).
/// 2. Computes `visibleSessionKeys`, the union of sessions open across non-background scenes, so
///    `AppResumeController` / `SyncCoordinator` resyncs every visible window in one pass.
/// 3. Resolves external routes (push notifications, App Intents, MenuBarExtra) deterministically via
///    `resolveTargetScene(for:)`.
@MainActor
@Observable
public final class SceneRegistry {
    public private(set) var scenes: [SceneID: SceneRegistration] = [:]
    public private(set) var isAppSuspended = false
    public private(set) var pendingRoute: HCSystemRoute?

    @ObservationIgnored private var aggregator = HCAppPhaseAggregator()
    @ObservationIgnored public var now: @Sendable () -> Date
    @ObservationIgnored public var onPhaseTransition: (@MainActor (HCAppPhaseTransition) -> Void)?

    public init(now: @escaping @Sendable () -> Date = Date.init) {
        self.now = now
    }

    public var sceneCount: Int { scenes.count }

    /// Union of `visibleSessionKey` across all registered scenes that are not in the `.background`.
    public var visibleSessionKeys: Set<String> {
        Set(
            scenes.values.compactMap { registration in
                guard registration.phase != .background else { return nil }
                return registration.visibleSessionKey
            }
        )
    }

    /// Union of `visibleSessionKey` across all registered scenes regardless of phase.
    public var allRegisteredSessionKeys: Set<String> {
        Set(scenes.values.compactMap(\.visibleSessionKey))
    }

    /// Updates a scene's lifecycle phase, refreshes `lastActivatedAt` on `.active`, and folds
    /// all scene phases into an app-level transition via `HCAppPhaseAggregator`.
    @discardableResult
    public func updatePhase(
        scene: SceneID,
        phase: HCScenePhase,
        isMainWindow: Bool = true
    ) -> HCAppPhaseTransition? {
        var entry = scenes[scene] ?? SceneRegistration(id: scene, phase: phase, isMainWindow: isMainWindow)
        entry.phase = phase
        entry.isMainWindow = isMainWindow
        if phase == .active {
            entry.lastActivatedAt = now()
        }
        scenes[scene] = entry

        let transition = aggregator.update(scene: scene.rawValue, phase: phase)
        isAppSuspended = aggregator.isSuspended
        if let transition {
            onPhaseTransition?(transition)
        }
        return transition
    }

    /// Records the session currently visible in `scene`.
    public func updateVisibleSession(
        scene: SceneID,
        sessionKey: String?,
        isMainWindow: Bool = true
    ) {
        var entry = scenes[scene] ?? SceneRegistration(id: scene, phase: .inactive, isMainWindow: isMainWindow)
        entry.visibleSessionKey = sessionKey
        entry.isMainWindow = isMainWindow
        scenes[scene] = entry
    }

    /// Removes a closed or discarded scene from the registry and re-evaluates app-level phase.
    @discardableResult
    public func remove(scene: SceneID) -> HCAppPhaseTransition? {
        guard scenes.removeValue(forKey: scene) != nil else { return nil }
        let transition = aggregator.remove(scene: scene.rawValue)
        isAppSuspended = aggregator.isSuspended
        if let transition {
            onPhaseTransition?(transition)
        }
        return transition
    }

    /// Clears `visibleSessionKey` across all registered scenes (for example, on account switch or sign-out)
    /// while preserving their lifecycle phases.
    public func clearAllVisibleSessions() {
        for key in scenes.keys {
            scenes[key]?.visibleSessionKey = nil
        }
    }

    /// Deterministic 3-tier target-window resolution (RFC-0001 Amendment 2 §4.3):
    /// 1. Active main scene already displaying `sessionKey` (most recently activated on tie).
    /// 2. Most recently activated active main scene.
    /// 3. `.deferUntilActive` when no active main scene exists.
    public func resolveTargetScene(for sessionKey: String?) -> SceneRouteResolution {
        let activeMainScenes = scenes.values.filter { $0.isMainWindow && $0.phase == .active }
        guard !activeMainScenes.isEmpty else { return .deferUntilActive }

        if let sessionKey, !sessionKey.isEmpty {
            let matching = activeMainScenes.filter { $0.visibleSessionKey == sessionKey }
            if let best = Self.pickMostRecent(from: matching) {
                return .existingSessionScene(best.id)
            }
        }

        if let best = Self.pickMostRecent(from: activeMainScenes) {
            return .mostRecentlyActiveScene(best.id)
        }
        return .deferUntilActive
    }

    public func enqueuePendingRoute(_ route: HCSystemRoute) {
        pendingRoute = route
    }

    public func takePendingRoute() -> HCSystemRoute? {
        let route = pendingRoute
        pendingRoute = nil
        return route
    }

    private static func pickMostRecent(from candidates: [SceneRegistration]) -> SceneRegistration? {
        candidates.max { lhs, rhs in
            let lhsDate = lhs.lastActivatedAt ?? .distantPast
            let rhsDate = rhs.lastActivatedAt ?? .distantPast
            if lhsDate != rhsDate {
                return lhsDate < rhsDate
            }
            return lhs.id.rawValue.uuidString < rhs.id.rawValue.uuidString
        }
    }
}
