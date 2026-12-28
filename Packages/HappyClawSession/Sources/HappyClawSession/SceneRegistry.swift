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

/// A deferred system route bound to the `AccountSession` that was active when it arrived.
/// `accountSessionID == nil` indicates the route arrived while signed out and may be adopted
/// by the next authenticated non-ephemeral `AccountSession`.
public struct PendingSceneRoute: Equatable, Sendable {
    public let route: HCSystemRoute
    public let accountSessionID: AccountSessionID?
    public let trigger: HCSystemRouteTrigger?

    public init(
        route: HCSystemRoute,
        accountSessionID: AccountSessionID? = nil,
        trigger: HCSystemRouteTrigger? = nil
    ) {
        self.route = route
        self.accountSessionID = accountSessionID
        self.trigger = trigger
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
    public private(set) var pendingRouteEntry: PendingSceneRoute?

    public var pendingRoute: HCSystemRoute? {
        pendingRouteEntry?.route
    }

    @ObservationIgnored private var aggregator = HCAppPhaseAggregator()
    @ObservationIgnored public var now: @Sendable () -> Date
    @ObservationIgnored public var onPhaseTransition: (@MainActor (HCAppPhaseTransition) -> Void)?
    /// Called when "at least one scene is active" flips. Unlike `onPhaseTransition`, it also fires
    /// for the first active scene of a process that was launched in the background (no scene was
    /// ever suspended, so no `.resumed` arrives).
    @ObservationIgnored public var onActiveSceneChange: (@MainActor (Bool) -> Void)?
    @ObservationIgnored private var reportedActiveScene = false

    /// Whether any registered scene is `.active`.
    public var hasActiveScene: Bool { scenes.values.contains { $0.phase == .active } }
    /// `true` whenever at least one scene is `.active` or `.inactive` (e.g. foreground notification
    /// Long-Look pull-down); `false` only when all scenes are backgrounded or none exist.
    public var hasForegroundScene: Bool { scenes.values.contains { $0.phase != .background } }

    private func reportActiveSceneIfChanged() {
        let active = hasActiveScene
        guard active != reportedActiveScene else { return }
        reportedActiveScene = active
        onActiveSceneChange?(active)
    }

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
        reportActiveSceneIfChanged()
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
        reportActiveSceneIfChanged()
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

    public func enqueuePendingRoute(
        _ route: HCSystemRoute,
        accountSessionID: AccountSessionID? = nil,
        trigger: HCSystemRouteTrigger? = nil
    ) {
        let normalizedTrigger = normalizeEnqueuedTrigger(trigger, for: accountSessionID)
        pendingRouteEntry = PendingSceneRoute(
            route: route,
            accountSessionID: accountSessionID,
            trigger: normalizedTrigger
        )
    }

    public func pendingRouteEntry(
        for accountSessionID: AccountSessionID?,
        allowSignedOutRoute: Bool = true
    ) -> PendingSceneRoute? {
        guard let entry = pendingRouteEntry else { return nil }
        let matchesAccount: Bool
        if entry.accountSessionID == accountSessionID {
            matchesAccount = true
        } else if allowSignedOutRoute, entry.accountSessionID == nil, accountSessionID != nil {
            matchesAccount = true
        } else {
            matchesAccount = false
        }
        guard matchesAccount else { return nil }
        return PendingSceneRoute(
            route: entry.route,
            accountSessionID: entry.accountSessionID,
            trigger: resolveTrigger(entry.trigger, for: accountSessionID)
        )
    }

    public func takePendingRouteEntry(
        for accountSessionID: AccountSessionID?,
        allowSignedOutRoute: Bool = true
    ) -> PendingSceneRoute? {
        guard let resolved = pendingRouteEntry(
            for: accountSessionID,
            allowSignedOutRoute: allowSignedOutRoute
        ) else {
            return nil
        }
        pendingRouteEntry = nil
        return resolved
    }

    public func takePendingRouteEntry() -> PendingSceneRoute? {
        guard let entry = pendingRouteEntry else { return nil }
        pendingRouteEntry = nil
        return PendingSceneRoute(
            route: entry.route,
            accountSessionID: entry.accountSessionID,
            trigger: resolveTrigger(entry.trigger, for: entry.accountSessionID)
        )
    }

    public func pendingRoute(
        for accountSessionID: AccountSessionID?,
        allowSignedOutRoute: Bool = true
    ) -> HCSystemRoute? {
        pendingRouteEntry(for: accountSessionID, allowSignedOutRoute: allowSignedOutRoute)?.route
    }

    public func takePendingRoute(
        for accountSessionID: AccountSessionID?,
        allowSignedOutRoute: Bool = true
    ) -> HCSystemRoute? {
        takePendingRouteEntry(for: accountSessionID, allowSignedOutRoute: allowSignedOutRoute)?.route
    }

    public func takePendingRoute() -> HCSystemRoute? {
        takePendingRouteEntry()?.route
    }

    private func normalizeEnqueuedTrigger(
        _ trigger: HCSystemRouteTrigger?,
        for accountSessionID: AccountSessionID?
    ) -> HCSystemRouteTrigger? {
        guard let trigger else { return nil }
        guard !trigger.isExpired(at: now()) else { return nil }
        if let accountSessionID {
            guard trigger.matchesSession(accountSessionID.rawValue) else { return nil }
            return trigger.binding(to: accountSessionID.rawValue)
        }
        return trigger
    }

    private func resolveTrigger(
        _ trigger: HCSystemRouteTrigger?,
        for accountSessionID: AccountSessionID?
    ) -> HCSystemRouteTrigger? {
        guard let trigger else { return nil }
        guard !trigger.isExpired(at: now()) else { return nil }
        guard trigger.matchesSession(accountSessionID?.rawValue) else { return nil }
        if let accountSessionID {
            return trigger.binding(to: accountSessionID.rawValue)
        }
        return trigger
    }

    /// Clears the stored pending route. When `accountSessionID` is non-nil, only drops a route
    /// owned by that specific session (preserving routes enqueued while signed out). When `nil`,
    /// clears unconditionally.
    public func clearPendingRoute(matching accountSessionID: AccountSessionID? = nil) {
        if let accountSessionID {
            if pendingRouteEntry?.accountSessionID == accountSessionID {
                pendingRouteEntry = nil
            }
        } else {
            pendingRouteEntry = nil
        }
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
