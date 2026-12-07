#if os(iOS)
import ActivityKit
import Foundation
import HappyClawCore

/// Unified single-island Fleet Live Activity attributes (inspired by Persona `FleetLiveActivity`).
/// Aggregates all active HappyClaw sessions and delegated work items into one Dynamic Island & Lock Screen activity.
struct HCFleetActivityAttributes: ActivityAttributes, Sendable {
    typealias ContentState = HCFleetState
    /// Login generation identifier so logout / server switch immediately ends stale activities.
    var identity: String
}

/// Legacy per-session Live Activity attributes retained across upgrades so existing activities
/// from earlier TestFlight builds render safely until `LiveActivityCoordinator` dismisses them.
struct HappyClawActivityAttributes: ActivityAttributes, Sendable {
    struct ContentState: Codable, Hashable, Sendable {
        var tool: String
        var needsAnswer: Bool
        var result: String?
    }
    var sessionKey: String
    var runID: String
    var workspace: String
    var session: String
    var startedAt: Date
    var deepLink: URL
}
#endif
