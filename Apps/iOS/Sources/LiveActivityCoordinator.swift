#if os(iOS)
import ActivityKit
import Foundation
import HappyClawCore
import HappyClawFeatures
import HappyClawKit

@MainActor
final class LiveActivityCoordinator {
    static let shared = LiveActivityCoordinator()

    private var revision = UUID()
    private var lastPublishedState: HCFleetState?
    private var lastPublishedActivityID: String?
    private var lastRefreshedAt: Date = .distantPast
    private var observedStartDates: [String: Date] = [:]
    private var observedIdentity: String?
    private var notifiedUnauthorizedGenerations: Set<String> = []
    private var notifiedStartFailureIdentities: Set<String> = []
    private var lastStartFailureIdentity: String?
    private var lastStartFailureAt: Date?
    private var legacyActivitiesCleared = false

    nonisolated static func isLiveActivityBuildEnabled(in infoDictionary: [String: Any]?) -> Bool {
        HCInfoPlistFlag.isLiveActivitiesBuildEnabled(in: infoDictionary)
    }

    nonisolated static func shouldNotifyUnauthorized(
        allowStart: Bool,
        enabled: Bool,
        areActivitiesEnabled: Bool,
        fleetState: HCFleetState
    ) -> Bool {
        allowStart && enabled && !areActivitiesEnabled && fleetState.hasActiveActivity
    }

    nonisolated static func shouldNotifyStartFailure(
        notifiedIdentities: Set<String>,
        identity: String
    ) -> Bool {
        HCFleetLifecyclePlanner.shouldNotifyStartFailure(
            notifiedIdentities: notifiedIdentities,
            identity: identity
        )
    }

    nonisolated static func lifecycleState(for activityState: ActivityState) -> HCFleetActivityLifecycleState {
        switch activityState {
        case .active:
            return .active
        case .stale:
            return .stale
        case .pending:
            return .pending
        case .ended:
            return .ended
        case .dismissed:
            return .dismissed
        @unknown default:
            return .ended
        }
    }

    func reconcile(store: AppStore, allowStart: Bool) async {
        let request = UUID()
        revision = request
        let generation = store.systemIdentityGeneration
        let identity = generation.uuidString
        let now = Date()

        // Immediately dismiss any live legacy per-session activities left behind by earlier builds.
        await dismissLegacyActivities(revision: request, generation: generation, store: store)
        guard revision == request, generation == store.systemIdentityGeneration else { return }

        if observedIdentity != identity {
            observedIdentity = identity
            observedStartDates = [:]
            lastStartFailureIdentity = nil
            lastStartFailureAt = nil
            notifiedStartFailureIdentities.removeAll()
        }

        let buildSupportsLiveActivities = Self.isLiveActivityBuildEnabled(in: Bundle.main.infoDictionary)
        let enabled = store.liveActivitiesEnabled && buildSupportsLiveActivities
        let isTemporarilyDisconnected = (store.connectionState == .authenticating)

        // Preserve stable first-observed start timestamps for sessions reported running by the server
        // without a local reducer timestamp, so Dynamic Island timers tick smoothly without jumping.
        let activitySessions = store.systemActivityStates
        var activeKeys: Set<String> = []
        for entry in activitySessions where entry.running {
            activeKeys.insert(entry.key)
            if let explicitStart = entry.startedAt {
                observedStartDates[entry.key] = explicitStart
            } else if observedStartDates[entry.key] == nil {
                observedStartDates[entry.key] = now
            }
        }
        observedStartDates = observedStartDates.filter { activeKeys.contains($0.key) }

        let fleetState = store.fleetLiveActivityState(now: now, fallbackStartDates: observedStartDates)
        let activitiesAuthorized = ActivityAuthorizationInfo().areActivitiesEnabled

        if Self.shouldNotifyUnauthorized(
            allowStart: allowStart,
            enabled: enabled,
            areActivitiesEnabled: activitiesAuthorized,
            fleetState: fleetState
        ), notifiedUnauthorizedGenerations.insert(identity).inserted {
            store.showToast("系统尚未允许实时活动，请在系统设置中开启 HappyClaw 实时活动。")
        }

        let existing = Activity<HCFleetActivityAttributes>.activities
        let existingByID = Dictionary(existing.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let descriptors = existing.map { activity in
            HCFleetExistingActivity(
                id: activity.id,
                identity: activity.attributes.identity,
                lifecycleState: Self.lifecycleState(for: activity.activityState)
            )
        }

        let secondsSinceRefresh = lastRefreshedAt == .distantPast
            ? TimeInterval.greatestFiniteMagnitude
            : now.timeIntervalSince(lastRefreshedAt)

        let plan = HCFleetLifecyclePlanner.planReconcile(
            existing: descriptors,
            identity: identity,
            enabled: enabled,
            allowStart: allowStart,
            areActivitiesAuthorized: activitiesAuthorized,
            isTemporarilyDisconnected: isTemporarilyDisconnected,
            state: fleetState,
            lastPublishedActivityID: lastPublishedActivityID,
            lastPublishedState: lastPublishedState,
            secondsSinceLastRefresh: secondsSinceRefresh
        )

        // End duplicate LIVE fleet activities immediately so only one unified island exists.
        // Ended/dismissed activities in retention are excluded by `planReconcile` and left untouched.
        for duplicateID in plan.duplicateLiveActivityIDs {
            guard revision == request, generation == store.systemIdentityGeneration else { return }
            guard let duplicate = existingByID[duplicateID] else { continue }
            await duplicate.end(
                ActivityContent(state: HCFleetState(avatarLook: fleetState.avatarLook), staleDate: nil),
                dismissalPolicy: .immediate
            )
            clearPublishedCache(ifMatching: duplicateID)
        }
        guard revision == request, generation == store.systemIdentityGeneration else { return }

        let primary = plan.primaryActivityID.flatMap { existingByID[$0] }

        switch plan.action {
        case .noop:
            return

        case let .update(state):
            guard let primary else { return }
            let staleDate = now.addingTimeInterval(HCFleetLifecyclePlanner.staleIntervalSeconds)
            await primary.update(ActivityContent(state: state, staleDate: staleDate))
            guard revision == request, generation == store.systemIdentityGeneration else { return }
            lastPublishedState = state
            lastPublishedActivityID = primary.id
            lastRefreshedAt = Date()

        case let .start(state):
            startActivity(state: state, identity: identity, now: now, store: store)

        case let .endGracefully(finalState, dismissAfterSeconds):
            guard let primary else { return }
            await primary.end(
                ActivityContent(state: finalState, staleDate: nil),
                dismissalPolicy: .after(now.addingTimeInterval(dismissAfterSeconds))
            )
            guard revision == request, generation == store.systemIdentityGeneration else { return }
            clearPublishedCache(ifMatching: primary.id)

        case let .endImmediately(finalState):
            guard let primary else { return }
            await primary.end(
                ActivityContent(state: finalState, staleDate: nil),
                dismissalPolicy: .immediate
            )
            guard revision == request, generation == store.systemIdentityGeneration else { return }
            clearPublishedCache(ifMatching: primary.id)
            if plan.shouldStartAfterImmediateEnd {
                startActivity(state: fleetState, identity: identity, now: Date(), store: store)
            }
        }
    }

    private func startActivity(state: HCFleetState, identity: String, now: Date, store: AppStore) {
        guard HCFleetLifecyclePlanner.shouldAttemptStartAfterFailure(
            lastFailureIdentity: lastStartFailureIdentity,
            lastFailureAt: lastStartFailureAt,
            identity: identity,
            now: now
        ) else { return }
        do {
            let staleDate = now.addingTimeInterval(HCFleetLifecyclePlanner.staleIntervalSeconds)
            let activity = try Activity.request(
                attributes: HCFleetActivityAttributes(identity: identity),
                content: ActivityContent(state: state, staleDate: staleDate),
                pushType: nil
            )
            lastPublishedState = state
            lastPublishedActivityID = activity.id
            lastRefreshedAt = Date()
            lastStartFailureIdentity = nil
            lastStartFailureAt = nil
            notifiedStartFailureIdentities.remove(identity)
        } catch {
            lastStartFailureIdentity = identity
            lastStartFailureAt = now
            if Self.shouldNotifyStartFailure(notifiedIdentities: notifiedStartFailureIdentities, identity: identity) {
                notifiedStartFailureIdentities.insert(identity)
                store.showToast("实时活动启动失败：\(error.localizedDescription)")
            }
        }
    }

    private func clearPublishedCache(ifMatching activityID: String) {
        if lastPublishedActivityID == activityID {
            lastPublishedActivityID = nil
            lastPublishedState = nil
            lastRefreshedAt = .distantPast
        }
    }

    private func dismissLegacyActivities(revision request: UUID, generation: UUID, store: AppStore) async {
        guard !legacyActivitiesCleared else { return }
        let legacy = Activity<HappyClawActivityAttributes>.activities.filter {
            Self.lifecycleState(for: $0.activityState).isLive
        }
        guard !legacy.isEmpty else {
            legacyActivitiesCleared = true
            return
        }
        for activity in legacy {
            guard revision == request, generation == store.systemIdentityGeneration else { return }
            let final = HappyClawActivityAttributes.ContentState(tool: "已升级", needsAnswer: false, result: "已升级")
            await activity.end(ActivityContent(state: final, staleDate: nil), dismissalPolicy: .immediate)
        }
        guard revision == request, generation == store.systemIdentityGeneration else { return }
        legacyActivitiesCleared = true
    }
}
#endif
