#if os(iOS)
import ActivityKit
import Foundation
import HappyClawCore
import HappyClawFeatures
import HappyClawKit

@MainActor
final class LiveActivityCoordinator {
    static let shared = LiveActivityCoordinator()

    private struct PendingRequest {
        let store: AppStore
        let allowStart: Bool
    }

    private var isReconciling = false
    private var pendingRequest: PendingRequest?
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
        if isReconciling {
            if let existing = pendingRequest {
                pendingRequest = PendingRequest(
                    store: store,
                    allowStart: existing.allowStart || allowStart
                )
            } else {
                pendingRequest = PendingRequest(store: store, allowStart: allowStart)
            }
            return
        }

        isReconciling = true
        let runner = Task { @MainActor in
            defer { self.isReconciling = false }
            var current = PendingRequest(store: store, allowStart: allowStart)
            while true {
                await self.performReconcile(store: current.store, allowStart: current.allowStart)
                guard let next = self.pendingRequest else { break }
                self.pendingRequest = nil
                current = next
            }
        }
        await runner.value
    }

    private func performReconcile(store: AppStore, allowStart: Bool) async {
        let generation = store.systemIdentityGeneration
        let identity = generation.uuidString
        let now = Date()

        // Immediately dismiss any live legacy per-session activities left behind by earlier builds.
        await dismissLegacyActivities(generation: generation, store: store)
        guard generation == store.systemIdentityGeneration else { return }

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
        if !isTemporarilyDisconnected {
            observedStartDates = observedStartDates.filter { activeKeys.contains($0.key) }
        }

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

        let descriptors = Self.currentFleetDescriptors()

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
            guard generation == store.systemIdentityGeneration else { return }
            await Self.endFleetActivity(
                id: duplicateID,
                finalState: HCFleetState(avatarLook: fleetState.avatarLook),
                dismissAfter: nil
            )
            clearPublishedCache(ifMatching: duplicateID)
        }
        guard generation == store.systemIdentityGeneration else { return }

        switch plan.action {
        case .noop:
            return

        case let .update(state):
            guard let primaryID = plan.primaryActivityID else { return }
            let staleDate = now.addingTimeInterval(HCFleetLifecyclePlanner.staleIntervalSeconds)
            await Self.updateFleetActivity(id: primaryID, state: state, staleDate: staleDate)
            lastPublishedState = state
            lastPublishedActivityID = primaryID
            lastRefreshedAt = Date()

        case let .start(state):
            startActivity(state: state, identity: identity, now: now, store: store)

        case let .endGracefully(finalState, dismissAfterSeconds):
            guard let primaryID = plan.primaryActivityID else { return }
            await Self.endFleetActivity(
                id: primaryID,
                finalState: finalState,
                dismissAfter: now.addingTimeInterval(dismissAfterSeconds)
            )
            clearPublishedCache(ifMatching: primaryID)

        case let .endImmediately(finalState):
            guard let primaryID = plan.primaryActivityID else { return }
            await Self.endFleetActivity(
                id: primaryID,
                finalState: finalState,
                dismissAfter: nil
            )
            clearPublishedCache(ifMatching: primaryID)
            if plan.shouldStartAfterImmediateEnd, generation == store.systemIdentityGeneration {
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
            let activityID = try Self.requestFleetActivity(
                identity: identity,
                state: state,
                staleDate: staleDate
            )
            lastPublishedState = state
            lastPublishedActivityID = activityID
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

    private func dismissLegacyActivities(generation: UUID, store: AppStore) async {
        guard !legacyActivitiesCleared else { return }
        let liveIDs = Self.liveLegacyActivityIDs()
        guard !liveIDs.isEmpty else {
            legacyActivitiesCleared = true
            return
        }
        for id in liveIDs {
            guard generation == store.systemIdentityGeneration else { return }
            await Self.endLegacyActivity(id: id)
        }
        guard generation == store.systemIdentityGeneration else { return }
        legacyActivitiesCleared = true
    }

    // MARK: - Nonisolated ActivityKit Boundary (Swift 6 Region-Based Isolation)

    /// Keep non-Sendable `Activity` handles strictly off `@MainActor` so calls to ActivityKit's
    /// concurrent `update` / `end` methods never transfer `@MainActor`-isolated values across executors.
    private nonisolated static func currentFleetDescriptors() -> [HCFleetExistingActivity] {
        Activity<HCFleetActivityAttributes>.activities.map { activity in
            HCFleetExistingActivity(
                id: activity.id,
                identity: activity.attributes.identity,
                lifecycleState: lifecycleState(for: activity.activityState)
            )
        }
    }

    private nonisolated static func requestFleetActivity(
        identity: String,
        state: HCFleetState,
        staleDate: Date
    ) throws -> String {
        let activity = try Activity.request(
            attributes: HCFleetActivityAttributes(identity: identity),
            content: ActivityContent(state: state, staleDate: staleDate),
            pushType: nil
        )
        return activity.id
    }

    private nonisolated static func updateFleetActivity(
        id: String,
        state: HCFleetState,
        staleDate: Date
    ) async {
        guard let activity = Activity<HCFleetActivityAttributes>.activities.first(where: { $0.id == id }) else {
            return
        }
        await activity.update(ActivityContent(state: state, staleDate: staleDate))
    }

    private nonisolated static func endFleetActivity(
        id: String,
        finalState: HCFleetState,
        dismissAfter: Date?
    ) async {
        guard let activity = Activity<HCFleetActivityAttributes>.activities.first(where: { $0.id == id }) else {
            return
        }
        let policy: ActivityUIDismissalPolicy = dismissAfter.map { .after($0) } ?? .immediate
        await activity.end(
            ActivityContent(state: finalState, staleDate: nil),
            dismissalPolicy: policy
        )
    }

    private nonisolated static func liveLegacyActivityIDs() -> [String] {
        Activity<HappyClawActivityAttributes>.activities
            .filter { lifecycleState(for: $0.activityState).isLive }
            .map(\.id)
    }

    private nonisolated static func endLegacyActivity(id: String) async {
        guard let activity = Activity<HappyClawActivityAttributes>.activities.first(where: { $0.id == id }) else {
            return
        }
        let final = HappyClawActivityAttributes.ContentState(tool: "已升级", needsAnswer: false, result: "已升级")
        await activity.end(ActivityContent(state: final, staleDate: nil), dismissalPolicy: .immediate)
    }
}
#endif
