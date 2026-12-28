import Foundation

// MARK: - Fleet Live Activity Lifecycle Planner (RFC-0002 §2.5 / §3.2 / §3.3)

public enum HCFleetActivityLifecycleState: String, Codable, Equatable, Hashable, Sendable {
    case idle
    case startPending = "start_pending"
    case active
    case ending
    case ended

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self))?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        self = HCFleetActivityLifecycleState(rawValue: raw) ?? .idle
    }
}

/// Snapshot of an existing local ActivityKit instance supplied to the pure planner.
public struct HCFleetExistingActivity: Equatable, Hashable, Sendable {
    public let activityId: String
    public let accountHash: String
    public let bindingTag: String
    public let fleetInstanceId: String
    public let privacyEpoch: Int
    public let startAttemptId: String
    public let lastRev: Int64
    public let lastEventTs: Int64
    public let isStale: Bool

    public init(
        activityId: String,
        accountHash: String,
        bindingTag: String,
        fleetInstanceId: String,
        privacyEpoch: Int,
        startAttemptId: String = "000000000000",
        lastRev: Int64 = 0,
        lastEventTs: Int64 = 0,
        isStale: Bool = false
    ) {
        self.activityId = activityId
        self.accountHash = accountHash
        self.bindingTag = bindingTag
        self.fleetInstanceId = fleetInstanceId
        self.privacyEpoch = privacyEpoch
        self.startAttemptId = startAttemptId
        self.lastRev = lastRev
        self.lastEventTs = lastEventTs
        self.isStale = isStale
    }
}

public enum HCFleetLifecycleAction: Equatable, Sendable {
    case startLocal(state: HCFleetState)
    case update(activityId: String, state: HCFleetState)
    case end(activityId: String, state: HCFleetState, immediate: Bool)
    case noOp(reason: String)
}

public struct HCFleetReconcilePlan: Equatable, Sendable {
    public let primaryActivityId: String?
    public let actions: [HCFleetLifecycleAction]
    public let duplicateActivityIdsToEnd: [String]
    public let foreignActivityIdsToEnd: [String]

    public init(
        primaryActivityId: String?,
        actions: [HCFleetLifecycleAction],
        duplicateActivityIdsToEnd: [String] = [],
        foreignActivityIdsToEnd: [String] = []
    ) {
        self.primaryActivityId = primaryActivityId
        self.actions = actions
        self.duplicateActivityIdsToEnd = duplicateActivityIdsToEnd
        self.foreignActivityIdsToEnd = foreignActivityIdsToEnd
    }
}

/// Pure, deterministic lifecycle planner enforcing:
/// - Single-source `(fleetInstanceId, rev, eventTs)` monotonicity (anti-regression);
/// - Authoritative single-island convergence (collapsing duplicate or foreign/stale-binding islands);
/// - Transient disconnect preservation (never tearing down an active island on brief socket drops).
public enum HCFleetLifecyclePlanner {
    /// Checks whether an incoming `(incomingInstanceId, incomingRev, incomingEventTs)` update
    /// strictly advances the active instance or switches to a new authoritative instance.
    public static func shouldApplyIncoming(
        currentInstanceId: String?,
        currentRev: Int64,
        currentEventTs: Int64,
        incomingInstanceId: String,
        incomingRev: Int64,
        incomingEventTs: Int64
    ) -> Bool {
        guard !incomingInstanceId.isEmpty else { return false }
        guard let currentInstanceId, !currentInstanceId.isEmpty else {
            return incomingRev >= 0 && incomingEventTs >= 0
        }
        if incomingInstanceId != currentInstanceId {
            // A different authoritative instance replaces the old one as long as timestamp doesn't go backwards.
            return incomingEventTs >= currentEventTs
        }
        // Same instance requires strict monotonicity on BOTH `rev` and `eventTs`.
        return incomingRev > currentRev && incomingEventTs >= currentEventTs
    }

    /// Plans deterministic lifecycle actions across all locally observed Live Activities.
    public static func plan(
        existingActivities: [HCFleetExistingActivity],
        expectedAccountHash: String,
        expectedBindingTag: String,
        minAllowedPrivacyEpoch: Int,
        authoritativeInstanceId: String?,
        authoritativeState: HCFleetActivityLifecycleState,
        desiredContentState: HCFleetState,
        isLiveActivityEnabled: Bool,
        isForeground: Bool,
        isTransientlyDisconnected: Bool
    ) -> HCFleetReconcilePlan {
        // 1. Partition activities into foreign/invalid vs matching current account/binding/epoch.
        var matching: [HCFleetExistingActivity] = []
        var foreignActivities: [HCFleetExistingActivity] = []

        for activity in existingActivities {
            let matchesIdentity = activity.accountHash == expectedAccountHash
                && activity.bindingTag == expectedBindingTag
                && activity.privacyEpoch >= minAllowedPrivacyEpoch
            let matchesAuthoritativeInstance: Bool = {
                guard let authoritativeInstanceId, !authoritativeInstanceId.isEmpty else {
                    return true
                }
                return activity.fleetInstanceId == authoritativeInstanceId
            }()
            if matchesIdentity && matchesAuthoritativeInstance {
                matching.append(activity)
            } else {
                foreignActivities.append(activity)
            }
        }
        let foreignIds = foreignActivities.map(\.activityId)

        // 2. Choose at most one primary activity (highest rev -> highest eventTs -> stable activityId)
        //    and collapse any duplicate islands immediately.
        let sortedMatching = matching.sorted { lhs, rhs in
            if lhs.lastRev != rhs.lastRev { return lhs.lastRev > rhs.lastRev }
            if lhs.lastEventTs != rhs.lastEventTs { return lhs.lastEventTs > rhs.lastEventTs }
            return lhs.activityId < rhs.activityId
        }
        let primary = sortedMatching.first
        let duplicateActivities = Array(sortedMatching.dropFirst())
        let duplicateIds = duplicateActivities.map(\.activityId)

        var actions: [HCFleetLifecycleAction] = []
        for activity in foreignActivities {
            actions.append(.end(
                activityId: activity.activityId,
                state: monotonicEndState(for: activity, desired: desiredContentState.redactedCopy()),
                immediate: true
            ))
        }
        for activity in duplicateActivities {
            actions.append(.end(
                activityId: activity.activityId,
                state: monotonicEndState(for: activity, desired: desiredContentState.redactedCopy()),
                immediate: true
            ))
        }

        // 3. Disabled feature tears down all activities immediately.
        if !isLiveActivityEnabled {
            if let primary {
                actions.append(.end(
                    activityId: primary.activityId,
                    state: monotonicEndState(for: primary, desired: desiredContentState.redactedCopy()),
                    immediate: true
                ))
            }
            if actions.isEmpty {
                actions.append(.noOp(reason: "live_activity_disabled"))
            }
            return HCFleetReconcilePlan(
                primaryActivityId: nil,
                actions: actions,
                duplicateActivityIdsToEnd: duplicateIds,
                foreignActivityIdsToEnd: foreignIds
            )
        }

        // 4. Preserve an existing active island across transient network disconnects instead of thrashing.
        if isTransientlyDisconnected, let primary {
            if actions.isEmpty {
                actions.append(.noOp(reason: "preserve_during_transient_disconnect"))
            }
            return HCFleetReconcilePlan(
                primaryActivityId: primary.activityId,
                actions: actions,
                duplicateActivityIdsToEnd: duplicateIds,
                foreignActivityIdsToEnd: foreignIds
            )
        }

        // 5. Authoritative ending/ended state or zero active work closes the primary island.
        let shouldEndPrimary = authoritativeState == .ending
            || authoritativeState == .ended
            || (desiredContentState.totalActiveCount == 0 && authoritativeState != .startPending)

        if let primary {
            if shouldEndPrimary {
                let immediate = desiredContentState.done == 0 && desiredContentState.failed == 0
                actions.append(.end(
                    activityId: primary.activityId,
                    state: monotonicEndState(for: primary, desired: desiredContentState),
                    immediate: immediate
                ))
                return HCFleetReconcilePlan(
                    primaryActivityId: nil,
                    actions: actions,
                    duplicateActivityIdsToEnd: duplicateIds,
                    foreignActivityIdsToEnd: foreignIds
                )
            }
            let incomingInstance = authoritativeInstanceId ?? primary.fleetInstanceId
            if shouldApplyIncoming(
                currentInstanceId: primary.fleetInstanceId,
                currentRev: primary.lastRev,
                currentEventTs: primary.lastEventTs,
                incomingInstanceId: incomingInstance,
                incomingRev: desiredContentState.rev,
                incomingEventTs: desiredContentState.eventTs
            ) {
                actions.append(.update(activityId: primary.activityId, state: desiredContentState))
            } else if actions.isEmpty {
                actions.append(.noOp(reason: "monotonic_guard_skipped_stale_update"))
            }
            return HCFleetReconcilePlan(
                primaryActivityId: primary.activityId,
                actions: actions,
                duplicateActivityIdsToEnd: duplicateIds,
                foreignActivityIdsToEnd: foreignIds
            )
        }

        // 6. No primary activity currently exists locally.
        if desiredContentState.totalActiveCount > 0 && isForeground && !isTransientlyDisconnected {
            if authoritativeState == .startPending {
                if actions.isEmpty {
                    actions.append(.noOp(reason: "awaiting_pending_start"))
                }
            } else {
                actions.append(.startLocal(state: desiredContentState))
            }
        } else if actions.isEmpty {
            actions.append(.noOp(reason: "idle_no_active_work"))
        }

        return HCFleetReconcilePlan(
            primaryActivityId: nil,
            actions: actions,
            duplicateActivityIdsToEnd: duplicateIds,
            foreignActivityIdsToEnd: foreignIds
        )
    }

    /// Returns `true` when ending `endedFleetInstanceId` should also add it to `revokedFleetInstanceIds`.
    /// Non-primary duplicate `activity_id`s belonging to a still-active, epoch-valid authoritative
    /// `fleetInstanceId` MUST end locally without revoking the surviving authoritative instance
    /// (RFC-0002 §2.4 case ② & §2.5).
    public static func shouldRevokeInstanceOnEnd(
        endedFleetInstanceId: String,
        authoritativeInstanceId: String?,
        authoritativeState: HCFleetActivityLifecycleState,
        authoritativeCreatedPrivacyEpoch: Int?,
        minAllowedPrivacyEpoch: Int,
        isLiveActivityEnabled: Bool
    ) -> Bool {
        guard !endedFleetInstanceId.isEmpty else { return false }
        let isSurvivingAuthoritative = isLiveActivityEnabled
            && endedFleetInstanceId == authoritativeInstanceId
            && (authoritativeState == .active || authoritativeState == .startPending)
            && (authoritativeCreatedPrivacyEpoch ?? 0) >= minAllowedPrivacyEpoch
        return !isSurvivingAuthoritative
    }

    /// Decides whether an ActivityKit `.ended`/`.dismissed` callback for `finishedActivityId` should
    /// revoke `finishedFleetInstanceId` locally and whether `.userDismissed` may be reported to the server.
    /// If another active/stale activity still owns `finishedFleetInstanceId` (duplicate collapse),
    /// neither local revocation nor server-side user-dismissal tombstoning may fire (RFC-0002 §2.4 case ②).
    public static func resolveActivityFinishedHandling(
        finishedActivityId: String,
        finishedFleetInstanceId: String,
        primaryActivityId: String?,
        currentFleetInstanceId: String?,
        survivingActivities: [HCFleetExistingActivity],
        dismissedByUser: Bool
    ) -> (shouldRevokeInstance: Bool, reportUserDismissed: Bool) {
        guard !finishedFleetInstanceId.isEmpty else { return (false, false) }
        let primaryStillOwns = primaryActivityId != nil
            && primaryActivityId != finishedActivityId
            && currentFleetInstanceId == finishedFleetInstanceId
        let anotherActivityOwns = survivingActivities.contains {
            $0.activityId != finishedActivityId && $0.fleetInstanceId == finishedFleetInstanceId
        }
        if primaryStillOwns || anotherActivityOwns {
            return (shouldRevokeInstance: false, reportUserDismissed: false)
        }
        return (shouldRevokeInstance: true, reportUserDismissed: dismissedByUser)
    }

    private static func monotonicEndState(
        for activity: HCFleetExistingActivity,
        desired: HCFleetState
    ) -> HCFleetState {
        HCFleetState(
            v: desired.v,
            rev: max(desired.rev, activity.lastRev + 1),
            eventTs: max(desired.eventTs, activity.lastEventTs + 1),
            needsYou: desired.needsYou,
            working: desired.working,
            failed: desired.failed,
            done: desired.done,
            redacted: desired.redacted,
            items: desired.items,
            avatarLook: desired.avatarLook
        )
    }
}
