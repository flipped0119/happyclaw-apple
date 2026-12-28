import Foundation
import HappyClawCore
import HappyClawDiagnostics
import HappyClawFeatureSupport
import HappyClawFeatures
import HappyClawKit
import HappyClawSession

#if canImport(ActivityKit) && canImport(UIKit)
import ActivityKit
import UIKit

enum HCActivityLifecycleEvent: Sendable {
    case pushToStartToken(String)
    case activityToken(activityID: String, attributes: HCFleetActivityAttributes, tokenHex: String)
    case activityFinished(activityID: String, attributes: HCFleetActivityAttributes, dismissedByUser: Bool)
}

struct HCActivityRuntimeSummary: Sendable, Equatable {
    let areActivitiesEnabled: Bool
    let activeActivityCount: Int
    let hasPushToStartToken: Bool
}

enum HCActivityExecutorError: Error, Sendable {
    case payloadBudgetExceeded
}

/// Strict Swift 6 ActivityKit executor (RFC-0002 §3.3).
/// Cross-isolation boundary accepts ONLY `activityID: String` and pure `Sendable` state/commands;
/// never wraps `Activity<HCFleetActivityAttributes>` in `@unchecked Sendable` or passes it across actors.
/// Always uses explicit `timestamp:` overloads for `activity.update(_:timestamp:)` and
/// `activity.end(_:dismissalPolicy:timestamp:)`.
actor HCActivityKitExecutor {
    private struct PendingUpdate: Sendable {
        let state: HCFleetState
        let staleDate: Date?
    }

    private struct PendingEnd: Sendable {
        let state: HCFleetState
        let immediate: Bool
        let dismissalDate: Date?
    }

    private static let endedRingCapacity = 256
    private var inFlightActivityIDs: Set<String> = []
    private var pendingUpdates: [String: PendingUpdate] = [:]
    private var pendingEnds: [String: PendingEnd] = [:]
    private var endedActivityRing: [String] = []
    private var endedActivitySet: Set<String> = []
    private var observationGeneration: UInt64 = 0
    private var pushToStartTask: Task<Void, Never>?
    private var activityUpdatesTask: Task<Void, Never>?
    private var observedActivityIDs: Set<String> = []
    private var perActivityTasks: [String: [Task<Void, Never>]] = [:]

    func runtimeSummary() -> HCActivityRuntimeSummary {
        let authEnabled = ActivityAuthorizationInfo().areActivitiesEnabled
        let activeCount = Activity<HCFleetActivityAttributes>.activities.filter {
            $0.activityState == .active || $0.activityState == .stale
        }.count
        let hasStartToken = Activity<HCFleetActivityAttributes>.pushToStartToken?.isEmpty == false
        return HCActivityRuntimeSummary(areActivitiesEnabled: authEnabled, activeActivityCount: activeCount, hasPushToStartToken: hasStartToken)
    }

    func areActivitiesEnabled() -> Bool { ActivityAuthorizationInfo().areActivitiesEnabled }

    func currentPushToStartTokenHex() -> String? {
        guard let data = Activity<HCFleetActivityAttributes>.pushToStartToken, !data.isEmpty else { return nil }
        return Self.hexString(data)
    }

    func enumerateActivities() -> [HCFleetExistingActivity] {
        Activity<HCFleetActivityAttributes>.activities.compactMap { activity in
            guard activity.activityState == .active || activity.activityState == .stale else { return nil }
            let attrs = activity.attributes
            let content = activity.content.state
            return HCFleetExistingActivity(
                activityId: activity.id, accountHash: attrs.accountHash, bindingTag: attrs.bindingTag,
                fleetInstanceId: attrs.fleetInstanceId, privacyEpoch: attrs.privacyEpoch,
                startAttemptId: attrs.startAttemptId, lastRev: content.rev,
                lastEventTs: content.eventTs, isStale: activity.activityState == .stale
            )
        }
    }

    func startObserving(onEvent: @escaping @Sendable (HCActivityLifecycleEvent) async -> Void) async {
        let gen = observationGeneration
        if let initialStart = currentPushToStartTokenHex() { await onEvent(.pushToStartToken(initialStart)) }
        if pushToStartTask == nil {
            pushToStartTask = Task {
                for await tokenData in Activity<HCFleetActivityAttributes>.pushToStartTokenUpdates {
                    guard !Task.isCancelled else { break }
                    await onEvent(.pushToStartToken(Self.hexString(tokenData)))
                }
            }
        }
        if activityUpdatesTask == nil {
            activityUpdatesTask = Task { [weak self] in
                for await activity in Activity<HCFleetActivityAttributes>.activityUpdates {
                    guard !Task.isCancelled else { break }
                    let activityID = activity.id
                    await self?.attachObserversForActivity(activityID: activityID, expectedGeneration: gen, onEvent: onEvent)
                }
            }
        }
        for activityID in Activity<HCFleetActivityAttributes>.activities.map(\.id) {
            attachObserversForActivity(activityID: activityID, expectedGeneration: gen, onEvent: onEvent)
        }
    }

    func observeActivity(activityID: String, onEvent: @escaping @Sendable (HCActivityLifecycleEvent) async -> Void) {
        attachObserversForActivity(activityID: activityID, expectedGeneration: observationGeneration, onEvent: onEvent)
    }

    func stopObserving() {
        observationGeneration &+= 1
        pushToStartTask?.cancel(); pushToStartTask = nil
        activityUpdatesTask?.cancel(); activityUpdatesTask = nil
        for tasks in perActivityTasks.values { tasks.forEach { $0.cancel() } }
        perActivityTasks.removeAll()
        observedActivityIDs.removeAll()
    }

    func requestActivity(attributes: HCFleetActivityAttributes, contentState: HCFleetState, staleDate: Date?) throws -> String {
        let fitted = HCFleetPayloadBudget.fitContentState(contentState)
        let attributesBytes = (try? HCFleetPayloadBudget.encodeCanonicalJSON(attributes).count) ?? Int.max
        guard HCFleetPayloadBudget.validateLocalPayload(attributesJSONBytes: attributesBytes, contentState: fitted) else {
            throw HCActivityExecutorError.payloadBudgetExceeded
        }
        let activity = try Activity<HCFleetActivityAttributes>.request(
            attributes: attributes, content: ActivityContent(state: fitted, staleDate: staleDate), pushType: .token
        )
        return activity.id
    }

    func enqueueUpdate(activityID: String, state: HCFleetState, staleDate: Date?) async {
        guard !endedActivitySet.contains(activityID), pendingEnds[activityID] == nil else { return }
        let fitted = HCFleetPayloadBudget.fitContentState(state)
        if let existing = pendingUpdates[activityID] {
            if fitted.rev > existing.state.rev || (fitted.rev == existing.state.rev && fitted.eventTs >= existing.state.eventTs) {
                pendingUpdates[activityID] = PendingUpdate(state: fitted, staleDate: staleDate)
            }
        } else {
            pendingUpdates[activityID] = PendingUpdate(state: fitted, staleDate: staleDate)
        }
        await drain(activityID: activityID)
    }

    func enqueueEnd(activityID: String, state: HCFleetState, immediate: Bool, dismissalDate: Date? = nil) async {
        guard !endedActivitySet.contains(activityID) else { return }
        pendingUpdates.removeValue(forKey: activityID)
        pendingEnds[activityID] = PendingEnd(
            state: HCFleetPayloadBudget.fitContentState(state), immediate: immediate, dismissalDate: dismissalDate
        )
        await drain(activityID: activityID)
    }

    func endAllActivitiesImmediate(redactedState: HCFleetState) async {
        for id in Activity<HCFleetActivityAttributes>.activities.map(\.id) {
            await enqueueEnd(activityID: id, state: redactedState.redactedCopy(), immediate: true)
        }
    }

    private func attachObserversForActivity(
        activityID: String, expectedGeneration: UInt64,
        onEvent: @escaping @Sendable (HCActivityLifecycleEvent) async -> Void
    ) {
        guard observationGeneration == expectedGeneration, observedActivityIDs.insert(activityID).inserted else { return }
        let tokenTask = Task { [weak self] in
            guard let activity = Self.resolveActivityNonisolated(id: activityID) else { return }
            let attributes = activity.attributes
            if let initial = activity.pushToken, !initial.isEmpty {
                await onEvent(.activityToken(activityID: activityID, attributes: attributes, tokenHex: Self.hexString(initial)))
            }
            for await tokenData in activity.pushTokenUpdates {
                guard !Task.isCancelled, await self?.isGenerationCurrent(expectedGeneration) == true else { break }
                await onEvent(.activityToken(activityID: activityID, attributes: attributes, tokenHex: Self.hexString(tokenData)))
            }
        }
        let stateTask = Task { [weak self] in
            guard let activity = Self.resolveActivityNonisolated(id: activityID) else { return }
            let attributes = activity.attributes
            for await state in activity.activityStateUpdates {
                guard !Task.isCancelled, await self?.isGenerationCurrent(expectedGeneration) == true else { break }
                switch state {
                case .dismissed:
                    await onEvent(.activityFinished(activityID: activityID, attributes: attributes, dismissedByUser: true))
                    await self?.detachActivityObserver(activityID: activityID)
                    return
                case .ended:
                    await onEvent(.activityFinished(activityID: activityID, attributes: attributes, dismissedByUser: false))
                    await self?.detachActivityObserver(activityID: activityID)
                    return
                case .active, .stale, .pending: break
                @unknown default: break
                }
            }
        }
        perActivityTasks[activityID] = [tokenTask, stateTask]
    }

    private func isGenerationCurrent(_ expected: UInt64) -> Bool { observationGeneration == expected }

    private func detachActivityObserver(activityID: String) {
        observedActivityIDs.remove(activityID)
        perActivityTasks.removeValue(forKey: activityID)?.forEach { $0.cancel() }
    }

    private func drain(activityID: String) async {
        guard !inFlightActivityIDs.contains(activityID) else { return }
        inFlightActivityIDs.insert(activityID)
        defer { inFlightActivityIDs.remove(activityID) }
        while true {
            if let endCmd = pendingEnds.removeValue(forKey: activityID) {
                pendingUpdates.removeValue(forKey: activityID)
                if let activity = Self.resolveActivityNonisolated(id: activityID) {
                    let current = activity.content.state
                    let nowFloor: Int64 = endCmd.immediate ? Int64(Date().timeIntervalSince1970) : 0
                    let clampedEventTs = max(endCmd.state.eventTs, max(current.eventTs + 1, nowFloor))
                    let clampedRev = max(endCmd.state.rev, current.rev + 1)
                    let clampedState = HCFleetState(
                        v: endCmd.state.v, rev: clampedRev, eventTs: clampedEventTs,
                        needsYou: endCmd.state.needsYou, working: endCmd.state.working,
                        failed: endCmd.state.failed, done: endCmd.state.done,
                        redacted: endCmd.state.redacted, items: endCmd.state.items,
                        avatarLook: endCmd.state.avatarLook
                    )
                    let content = ActivityContent(state: clampedState, staleDate: nil)
                    let policy: ActivityUIDismissalPolicy = endCmd.immediate ? .immediate : (endCmd.dismissalDate.map { .after($0) } ?? .default)
                    let ts = Date(timeIntervalSince1970: TimeInterval(max(1, clampedEventTs)))
                    await activity.end(content, dismissalPolicy: policy, timestamp: ts)
                }
                recordEnded(activityID: activityID)
                return
            }
            guard let updateCmd = pendingUpdates.removeValue(forKey: activityID) else { return }
            guard let activity = Self.resolveActivityNonisolated(id: activityID),
                  activity.activityState == .active || activity.activityState == .stale else {
                recordEnded(activityID: activityID)
                return
            }
            let content = ActivityContent(state: updateCmd.state, staleDate: updateCmd.staleDate)
            let ts = Date(timeIntervalSince1970: TimeInterval(max(0, updateCmd.state.eventTs)))
            await activity.update(content, timestamp: ts)
        }
    }

    nonisolated private static func resolveActivityNonisolated(id: String) -> Activity<HCFleetActivityAttributes>? {
        Activity<HCFleetActivityAttributes>.activities.first(where: { $0.id == id })
    }

    private func recordEnded(activityID: String) {
        guard endedActivitySet.insert(activityID).inserted else { return }
        endedActivityRing.append(activityID)
        if endedActivityRing.count > Self.endedRingCapacity {
            endedActivitySet.remove(endedActivityRing.removeFirst())
        }
    }

    nonisolated static func hexString(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
}

/// Host-app iOS coordinator implementing `AccountSessionLiveActivityHook` &
/// `AccountSessionFleetFrameConsuming` (RFC-0002 §3.3).
@MainActor
final class LiveActivityCoordinator: AccountSessionFleetFrameConsuming {
    private static let maxReconcileAttempts = 3
    private static let staleDateHorizonSeconds: TimeInterval = 300

    private weak var session: AccountSession?
    private weak var policyCoordinator: APNsDevicePolicyCoordinator?
    private let preferences: PreferencesStore?
    private let executor = HCActivityKitExecutor()
    private let now: @Sendable () -> Date

    private var generation: UInt64 = 0
    private var isClosing: Bool = false
    private var primaryActivityID: String?
    private var currentFleetInstanceID: String?
    private var lastSubmittedStartToken: (bindingId: String, tokenHex: String)?
    private var inFlightStartToken: (bindingId: String, tokenHex: String)?
    private var lastActivityPushTokenByID: [String: String] = [:]
    private var lastReconcileAt: Date?
    private var lastStatusMessage: String?
    private var cachedRuntimeSummary = HCActivityRuntimeSummary(areActivitiesEnabled: false, activeActivityCount: 0, hasPushToStartToken: false)

    init(
        session: AccountSession,
        policyCoordinator: APNsDevicePolicyCoordinator,
        preferences: PreferencesStore? = nil,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.session = session
        self.policyCoordinator = policyCoordinator
        self.preferences = preferences ?? session.store.appEnvironment?.preferences
        self.now = now
    }

    var diagnosticSnapshot: HCLiveActivityDiagnosticSnapshot {
        let supported = HCInfoPlistFlag.isLiveActivitiesBuildEnabled()
        let authEnabled = supported ? ActivityAuthorizationInfo().areActivitiesEnabled : false
        return HCLiveActivityDiagnosticSnapshot(
            isSupportedOnPlatform: supported, areActivitiesEnabled: authEnabled,
            isFeatureEnabled: preferences?.liveActivitiesEnabled ?? true,
            activeActivityCount: cachedRuntimeSummary.activeActivityCount,
            primaryActivityID: primaryActivityID, fleetInstanceID: currentFleetInstanceID,
            hasPushToStartToken: lastSubmittedStartToken != nil || cachedRuntimeSummary.hasPushToStartToken,
            hasActivityPushToken: !lastActivityPushTokenByID.isEmpty,
            lastReconcileAt: lastReconcileAt, lastStatusMessage: lastStatusMessage,
            activationState: policyCoordinator?.activationState ?? .created
        )
    }

    // MARK: - Lifecycle Entry Points

    func startAndReconcile() async {
        guard !isClosing, HCInfoPlistFlag.isLiveActivitiesBuildEnabled(), let session, !session.isClosed else { return }
        let capturedGen = generation
        await executor.startObserving { [weak self] event in
            await self?.handleExecutorEvent(event, expectedGeneration: capturedGen)
        }
        await refreshCachedRuntimeSummary()
        await reconcileWithServer()
    }

    func handleFleetSignal(reason: String) async {
        guard !isClosing, HCInfoPlistFlag.isLiveActivitiesBuildEnabled() else { return }
        lastStatusMessage = "收到刷新信号（\(reason)）"
        await reconcileWithServer()
    }

    func handleFleetSnapshotFrame(_ frame: FleetSnapshotWireFrame) async {
        guard !isClosing, HCInfoPlistFlag.isLiveActivitiesBuildEnabled(),
              let policyCoordinator, let identity = policyCoordinator.currentBindingIdentity,
              identity.bindingTag == frame.bindingTag else { return }
        let currentGen = generation
        let coreState = HCFleetState(wire: frame.contentState)
        let effectiveState = policyCoordinator.canPublishPlaintext() ? coreState : coreState.redactedCopy()
        let existing = await executor.enumerateActivities()
        guard !isClosing, generation == currentGen else { return }
        let authEnabled = await executor.areActivitiesEnabled()
        guard !isClosing, generation == currentGen else { return }
        let isEnabled = (preferences?.liveActivitiesEnabled ?? true) && authEnabled
        let plan = HCFleetLifecyclePlanner.plan(
            existingActivities: existing, expectedAccountHash: identity.accountHash, expectedBindingTag: identity.bindingTag,
            minAllowedPrivacyEpoch: policyCoordinator.localMinAllowedPrivacyEpoch,
            authoritativeInstanceId: frame.fleetInstanceId,
            authoritativeState: HCFleetActivityLifecycleState(rawValue: frame.state) ?? .active,
            desiredContentState: effectiveState, isLiveActivityEnabled: isEnabled,
            isForeground: UIApplication.shared.applicationState == .active,
            isTransientlyDisconnected: !(session?.store.wsConnected ?? false)
        )
        await execute(plan: plan, expectedGeneration: currentGen, authoritativeInstanceID: frame.fleetInstanceId)
        await refreshCachedRuntimeSummary()
    }

    func handlePolicyOrPreferenceChange() async {
        guard !isClosing, HCInfoPlistFlag.isLiveActivitiesBuildEnabled(), let policyCoordinator else { return }
        if !(preferences?.liveActivitiesEnabled ?? true) {
            await executor.endAllActivitiesImmediate(redactedState: HCFleetState(rev: 0, eventTs: Int64(now().timeIntervalSince1970), redacted: true))
            await sendDeviceTokenDelete(reason: .disabled)
            lastSubmittedStartToken = nil
            primaryActivityID = nil
            currentFleetInstanceID = nil
            lastStatusMessage = "已关闭灵动岛实时活动"
            await refreshCachedRuntimeSummary()
            return
        }
        if !policyCoordinator.canPublishPlaintext() {
            let nowTs = Int64(now().timeIntervalSince1970)
            for item in await executor.enumerateActivities()
            where item.privacyEpoch < policyCoordinator.localMinAllowedPrivacyEpoch || policyCoordinator.revokedFleetInstanceIds.contains(item.fleetInstanceId) {
                let endState = HCFleetState(rev: item.lastRev + 1, eventTs: max(nowTs, item.lastEventTs + 1), redacted: true)
                await executor.enqueueEnd(activityID: item.activityId, state: endState, immediate: true)
            }
        }
        guard !policyCoordinator.pendingPolicySync else {
            await refreshCachedRuntimeSummary()
            return
        }
        await ensurePushToStartTokenUploadedIfNeeded()
        await reconcileWithServer()
    }

    func prepareForClose(reason: AccountCloseReason) {
        isClosing = true
        generation &+= 1
        let exec = executor
        Task { await exec.stopObserving() }
    }

    func stop(reason: AccountCloseReason) async {
        await executor.stopObserving()
        await executor.endAllActivitiesImmediate(redactedState: HCFleetState(rev: 0, eventTs: Int64(now().timeIntervalSince1970), redacted: true))
        primaryActivityID = nil
        currentFleetInstanceID = nil
        lastSubmittedStartToken = nil
        lastActivityPushTokenByID.removeAll()
        await refreshCachedRuntimeSummary()
    }

    // MARK: - Executor Events & Strict Snapshot-Before-Enumerate Reconcile

    private func handleExecutorEvent(_ event: HCActivityLifecycleEvent, expectedGeneration: UInt64) async {
        guard !isClosing, generation == expectedGeneration else { return }
        switch event {
        case let .pushToStartToken(hex):
            await uploadPushToStartToken(hex)
        case let .activityToken(activityID, attributes, tokenHex):
            await uploadActivityUpdateToken(activityID: activityID, attributes: attributes, pushTokenHex: tokenHex)
        case let .activityFinished(activityID, attributes, dismissedByUser):
            lastActivityPushTokenByID.removeValue(forKey: activityID)
            if primaryActivityID == activityID { primaryActivityID = nil }
            await reportActivityFinished(activityID: activityID, attributes: attributes, reason: dismissedByUser ? .userDismissed : .ended)
        }
        await refreshCachedRuntimeSummary()
    }

    private func refreshCachedRuntimeSummary() async { cachedRuntimeSummary = await executor.runtimeSummary() }

    private func reconcileWithServer() async {
        guard !isClosing, let session, !session.isClosed, let client = session.apiClient,
              let policyCoordinator, let identity = policyCoordinator.currentBindingIdentity else { return }
        let capturedGen = generation
        let authEnabled = await executor.areActivitiesEnabled()
        let isEnabled = (preferences?.liveActivitiesEnabled ?? true) && authEnabled
        if isEnabled {
            await ensurePushToStartTokenUploadedIfNeeded()
        }

        for attempt in 1...Self.maxReconcileAttempts {
            guard !isClosing, generation == capturedGen, !session.isClosed else { return }

            // Step 1: Fetch server snapshot FIRST for authoritative `(row_version, binding_token_revision)`.
            let snapshot: APNsLiveActivitySnapshotResponse
            do {
                snapshot = try await client.fetchLiveActivitySnapshot(
                    deviceId: identity.deviceId, bindingId: identity.bindingId, deviceSecret: identity.deviceSecret
                )
            } catch {
                lastStatusMessage = "拉取灵动岛快照失败：\(error.localizedDescription)"
                return
            }
            guard !isClosing, generation == capturedGen, !session.isClosed else { return }
            policyCoordinator.updateBindingTokenRevision(snapshot.bindingTokenRevision)

            // Step 2: Re-enumerate local `Activity.activities` AFTER fetching snapshot.
            let localActivities = await executor.enumerateActivities()
            guard !isClosing, generation == capturedGen, !session.isClosed else { return }

            var nextGen = 1
            policyCoordinator.updatePersistedBindingRecord { record in
                record.reconciliationGen += 1
                nextGen = record.reconciliationGen
            }
            let reconcileReq = APNsLiveActivityReconcileRequest(
                deviceId: identity.deviceId, deviceSecret: identity.deviceSecret, bindingId: identity.bindingId,
                reconciliationGen: nextGen, observedRowVersion: snapshot.rowVersion,
                observedBindingTokenRevision: snapshot.bindingTokenRevision,
                activeActivities: localActivities.map { APNsLiveActivityActiveRecord(activityId: $0.activityId, fleetInstanceId: $0.fleetInstanceId) }
            )

            // Step 3: Submit `POST /reconcile` (retry up to 3 times on `409 reconcile_retry_required`).
            let reconcileResp: APNsLiveActivityReconcileResponse
            do {
                reconcileResp = try await client.reconcileLiveActivities(reconcileReq)
            } catch let HappyClawAPIError.serverError(status, _, code, _, _)
                where status == 409 && code?.lowercased() == "reconcile_retry_required" && attempt < Self.maxReconcileAttempts {
                continue
            } catch {
                lastStatusMessage = "灵动岛对账失败：\(error.localizedDescription)"
                return
            }
            guard !isClosing, generation == capturedGen, !session.isClosed else { return }

            policyCoordinator.updateBindingTokenRevision(reconcileResp.bindingTokenRevision)
            lastReconcileAt = now()

            let nowTs = Int64(now().timeIntervalSince1970)
            let snapshotLifecycleState = HCFleetActivityLifecycleState(rawValue: snapshot.state) ?? .idle
            for obsoleteId in reconcileResp.shouldEndActivityIds {
                let matched = localActivities.first(where: { $0.activityId == obsoleteId })
                if let inst = matched?.fleetInstanceId,
                   HCFleetLifecyclePlanner.shouldRevokeInstanceOnEnd(
                       endedFleetInstanceId: inst,
                       authoritativeInstanceId: snapshot.fleetInstanceId,
                       authoritativeState: snapshotLifecycleState,
                       authoritativeCreatedPrivacyEpoch: snapshot.createdPrivacyEpoch,
                       minAllowedPrivacyEpoch: policyCoordinator.localMinAllowedPrivacyEpoch,
                       isLiveActivityEnabled: isEnabled
                   ) {
                    policyCoordinator.revokeLiveActivityInstance(inst)
                }
                let endState = HCFleetState(rev: (matched?.lastRev ?? 0) + 1, eventTs: max(nowTs, (matched?.lastEventTs ?? 0) + 1), redacted: true)
                await executor.enqueueEnd(activityID: obsoleteId, state: endState, immediate: true)
            }

            // NEVER restore revoked old islands from `Activity.activities` into `allowedFleetInstanceIds`.
            let coreState = HCFleetState(wire: snapshot.contentState)
            if let authInstanceId = snapshot.fleetInstanceId, let createdEpoch = snapshot.createdPrivacyEpoch {
                _ = policyCoordinator.admitLiveActivityInstanceIfEligible(
                    fleetInstanceId: authInstanceId, createdPrivacyEpoch: createdEpoch, contentRedacted: coreState.redacted
                )
            }

            let remaining = await executor.enumerateActivities()
            guard !isClosing, generation == capturedGen, !session.isClosed else { return }

            let effectiveState = policyCoordinator.canPublishPlaintext() ? coreState : coreState.redactedCopy()
            let plan = HCFleetLifecyclePlanner.plan(
                existingActivities: remaining, expectedAccountHash: identity.accountHash, expectedBindingTag: identity.bindingTag,
                minAllowedPrivacyEpoch: policyCoordinator.localMinAllowedPrivacyEpoch,
                authoritativeInstanceId: snapshot.fleetInstanceId,
                authoritativeState: HCFleetActivityLifecycleState(rawValue: snapshot.state) ?? .idle,
                desiredContentState: effectiveState, isLiveActivityEnabled: isEnabled,
                isForeground: UIApplication.shared.applicationState == .active,
                isTransientlyDisconnected: !session.store.wsConnected
            )
            await execute(plan: plan, expectedGeneration: capturedGen, authoritativeInstanceID: snapshot.fleetInstanceId)
            await refreshCachedRuntimeSummary()
            lastStatusMessage = nil
            return
        }
    }

    // MARK: - Plan Execution, Foreground Claim Rollback & Token Reporting

    private func execute(plan: HCFleetReconcilePlan, expectedGeneration: UInt64, authoritativeInstanceID: String?) async {
        guard !isClosing, generation == expectedGeneration else { return }
        primaryActivityID = plan.primaryActivityId
        if let authoritativeInstanceID { currentFleetInstanceID = authoritativeInstanceID }
        for action in plan.actions {
            guard !isClosing, generation == expectedGeneration else { return }
            switch action {
            case .startLocal:
                await claimAndStartLocalActivity(expectedGeneration: expectedGeneration)
            case let .update(activityId, state):
                let stale = Date(timeIntervalSince1970: TimeInterval(state.eventTs) + Self.staleDateHorizonSeconds)
                await executor.enqueueUpdate(activityID: activityId, state: state, staleDate: stale)
            case let .end(activityId, state, immediate):
                let dismissal: Date? = immediate ? nil : Date(timeIntervalSince1970: TimeInterval(state.eventTs) + 180)
                await executor.enqueueEnd(activityID: activityId, state: state, immediate: immediate, dismissalDate: dismissal)
                if primaryActivityID == activityId { primaryActivityID = nil }
            case .noOp: break
            }
        }
    }

    private func claimAndStartLocalActivity(expectedGeneration: UInt64) async {
        guard !isClosing, generation == expectedGeneration, let session, !session.isClosed,
              let client = session.apiClient, let policyCoordinator,
              let identity = policyCoordinator.currentBindingIdentity, await executor.areActivitiesEnabled() else { return }
        let claim: APNsLiveActivityClaimResponse
        do {
            claim = try await client.claimLiveActivity(APNsLiveActivityClaimRequest(
                deviceId: identity.deviceId, deviceSecret: identity.deviceSecret, bindingId: identity.bindingId
            ))
        } catch {
            lastStatusMessage = "申领本地灵动岛失败：\(error.localizedDescription)"
            return
        }
        guard !isClosing, generation == expectedGeneration, !session.isClosed,
              policyCoordinator.currentBindingIdentity == identity else {
            await abortClaim(client: client, identity: identity, claim: claim)
            return
        }
        let attributes = HCFleetActivityAttributes(
            accountHash: identity.accountHash, bindingTag: claim.bindingTag,
            fleetInstanceId: claim.fleetInstanceId, privacyEpoch: claim.privacyEpoch, startAttemptId: claim.startAttemptId
        )
        let claimedCoreState = HCFleetState(wire: claim.contentState)
        let effectiveState = policyCoordinator.canPublishPlaintext() ? claimedCoreState : claimedCoreState.redactedCopy()
        let staleDate = Date(timeIntervalSince1970: TimeInterval(max(effectiveState.eventTs, claim.eventTs)) + Self.staleDateHorizonSeconds)
        let admitted = policyCoordinator.admitLiveActivityInstanceIfEligible(
            fleetInstanceId: claim.fleetInstanceId, createdPrivacyEpoch: claim.privacyEpoch, contentRedacted: effectiveState.redacted
        )
        do {
            let newActivityID = try await executor.requestActivity(attributes: attributes, contentState: effectiveState, staleDate: staleDate)
            primaryActivityID = newActivityID
            currentFleetInstanceID = claim.fleetInstanceId
            await executor.observeActivity(activityID: newActivityID) { [weak self] event in
                await self?.handleExecutorEvent(event, expectedGeneration: expectedGeneration)
            }
        } catch {
            if admitted {
                policyCoordinator.revokeLiveActivityInstance(claim.fleetInstanceId)
            }
            await abortClaim(client: client, identity: identity, claim: claim)
            lastStatusMessage = "启动本地灵动岛失败，已回滚服务端占位：\(error.localizedDescription)"
        }
    }

    private func abortClaim(client: HappyClawAPIClient, identity: APNsDeviceIdentity, claim: APNsLiveActivityClaimResponse) async {
        _ = try? await client.deleteLiveActivityToken(.activityClaimAborted(
            deviceId: identity.deviceId, deviceSecret: identity.deviceSecret, bindingId: identity.bindingId,
            fleetInstanceId: claim.fleetInstanceId, startAttemptId: claim.startAttemptId, expectedRowVersion: claim.rowVersion
        ))
    }

    private func ensurePushToStartTokenUploadedIfNeeded() async {
        guard !isClosing, (preferences?.liveActivitiesEnabled ?? true),
              let hex = await executor.currentPushToStartTokenHex(), !hex.isEmpty else { return }
        await uploadPushToStartToken(hex)
    }

    private func uploadPushToStartToken(_ tokenHex: String) async {
        guard !isClosing, !tokenHex.isEmpty,
              let session, !session.isClosed, let client = session.apiClient,
              let policyCoordinator, let identity = policyCoordinator.currentBindingIdentity else { return }
        if let submitted = lastSubmittedStartToken,
           submitted.bindingId == identity.bindingId,
           submitted.tokenHex == tokenHex {
            return
        }
        if let inFlight = inFlightStartToken,
           inFlight.bindingId == identity.bindingId,
           inFlight.tokenHex == tokenHex {
            return
        }
        inFlightStartToken = (bindingId: identity.bindingId, tokenHex: tokenHex)
        defer {
            if inFlightStartToken?.bindingId == identity.bindingId,
               inFlightStartToken?.tokenHex == tokenHex {
                inFlightStartToken = nil
            }
        }
        var nextSeq = 1
        policyCoordinator.updatePersistedBindingRecord { record in
            record.startTokenOpSeq += 1
            nextSeq = record.startTokenOpSeq
        }
        do {
            let resp = try await client.registerLiveActivityStartToken(APNsLiveActivityStartTokenRequest(
                deviceId: identity.deviceId, deviceSecret: identity.deviceSecret, bindingId: identity.bindingId,
                startTokenOpSeq: nextSeq, pushToStartToken: tokenHex,
                bundleId: Bundle.main.bundleIdentifier, environment: Self.currentAPNsEnvironment
            ))
            guard !isClosing else { return }
            lastSubmittedStartToken = (bindingId: identity.bindingId, tokenHex: tokenHex)
            policyCoordinator.updateBindingTokenRevision(resp.bindingTokenRevision)
        } catch {
            lastStatusMessage = "上报灵动岛启动令牌失败：\(error.localizedDescription)"
        }
    }

    private func uploadActivityUpdateToken(activityID: String, attributes: HCFleetActivityAttributes, pushTokenHex: String) async {
        guard !isClosing, !pushTokenHex.isEmpty, lastActivityPushTokenByID[activityID] != pushTokenHex,
              let session, !session.isClosed, let client = session.apiClient,
              let policyCoordinator, let identity = policyCoordinator.currentBindingIdentity else { return }
        guard attributes.accountHash == identity.accountHash, attributes.bindingTag == identity.bindingTag else {
            await executor.enqueueEnd(activityID: activityID, state: HCFleetState(rev: 1, eventTs: Int64(now().timeIntervalSince1970), redacted: true), immediate: true)
            return
        }
        var nextSeq = 1
        policyCoordinator.updatePersistedBindingRecord { record in
            nextSeq = (record.tokenOpSeqByActivityId[activityID] ?? 0) + 1
            record.tokenOpSeqByActivityId[activityID] = nextSeq
        }
        do {
            let resp = try await client.registerLiveActivityUpdateToken(APNsLiveActivityUpdateTokenRequest(
                deviceId: identity.deviceId, deviceSecret: identity.deviceSecret, bindingId: identity.bindingId,
                activityId: activityID, fleetInstanceId: attributes.fleetInstanceId, startAttemptId: attributes.startAttemptId,
                pushToken: pushTokenHex, tokenOpSeq: nextSeq, bundleId: Bundle.main.bundleIdentifier, environment: Self.currentAPNsEnvironment
            ))
            guard !isClosing else { return }
            lastActivityPushTokenByID[activityID] = pushTokenHex
            policyCoordinator.updateBindingTokenRevision(resp.bindingTokenRevision)
            let coreState = HCFleetState(wire: resp.contentState)
            if resp.shouldEnd {
                let respState = HCFleetActivityLifecycleState(rawValue: resp.state) ?? .idle
                if HCFleetLifecyclePlanner.shouldRevokeInstanceOnEnd(
                    endedFleetInstanceId: attributes.fleetInstanceId,
                    authoritativeInstanceId: resp.fleetInstanceId,
                    authoritativeState: respState,
                    authoritativeCreatedPrivacyEpoch: resp.createdPrivacyEpoch,
                    minAllowedPrivacyEpoch: policyCoordinator.localMinAllowedPrivacyEpoch,
                    isLiveActivityEnabled: preferences?.liveActivitiesEnabled ?? true
                ) {
                    policyCoordinator.revokeLiveActivityInstance(attributes.fleetInstanceId)
                }
                await executor.enqueueEnd(activityID: activityID, state: coreState.redactedCopy(), immediate: true)
                return
            }
            _ = policyCoordinator.admitLiveActivityInstanceIfEligible(
                fleetInstanceId: resp.fleetInstanceId, createdPrivacyEpoch: resp.createdPrivacyEpoch, contentRedacted: coreState.redacted
            )
            let effective = policyCoordinator.canPublishPlaintext() ? coreState : coreState.redactedCopy()
            let stale = Date(timeIntervalSince1970: TimeInterval(effective.eventTs) + Self.staleDateHorizonSeconds)
            await executor.enqueueUpdate(activityID: activityID, state: effective, staleDate: stale)
        } catch {
            lastStatusMessage = "上报灵动岛更新令牌失败：\(error.localizedDescription)"
        }
    }

    private func reportActivityFinished(activityID: String, attributes: HCFleetActivityAttributes, reason: APNsLiveActivityDeleteTokenRequest.ActivityEndReason) async {
        guard let session, let client = session.apiClient, let policyCoordinator,
              let identity = policyCoordinator.currentBindingIdentity,
              attributes.accountHash == identity.accountHash, attributes.bindingTag == identity.bindingTag else { return }
        let surviving = await executor.enumerateActivities()
        let handling = HCFleetLifecyclePlanner.resolveActivityFinishedHandling(
            finishedActivityId: activityID,
            finishedFleetInstanceId: attributes.fleetInstanceId,
            primaryActivityId: primaryActivityID,
            currentFleetInstanceId: currentFleetInstanceID,
            survivingActivities: surviving,
            dismissedByUser: reason == .userDismissed
        )
        if handling.shouldRevokeInstance {
            policyCoordinator.revokeLiveActivityInstance(attributes.fleetInstanceId)
        }
        let effectiveReason: APNsLiveActivityDeleteTokenRequest.ActivityEndReason = handling.reportUserDismissed ? .userDismissed : .ended
        var nextSeq = 1
        policyCoordinator.updatePersistedBindingRecord { record in
            nextSeq = (record.tokenOpSeqByActivityId[activityID] ?? 0) + 1
            record.tokenOpSeqByActivityId[activityID] = nextSeq
        }
        if let resp = try? await client.deleteLiveActivityToken(.activityFinished(
            deviceId: identity.deviceId, deviceSecret: identity.deviceSecret, bindingId: identity.bindingId,
            fleetInstanceId: attributes.fleetInstanceId, activityId: activityID, tokenOpSeq: nextSeq, reason: effectiveReason
        )) {
            policyCoordinator.updateBindingTokenRevision(resp.bindingTokenRevision)
        }
    }

    private func sendDeviceTokenDelete(reason: APNsLiveActivityDeleteTokenRequest.DeviceDeleteReason) async {
        guard let session, let client = session.apiClient, let policyCoordinator,
              let identity = policyCoordinator.currentBindingIdentity else { return }
        if let resp = try? await client.deleteLiveActivityToken(.device(
            deviceId: identity.deviceId, deviceSecret: identity.deviceSecret, bindingId: identity.bindingId,
            deleteOpId: UUID().uuidString.lowercased(), expectedBindingTokenRevision: policyCoordinator.lastBindingTokenRevision, reason: reason
        )) {
            policyCoordinator.updateBindingTokenRevision(resp.bindingTokenRevision)
        }
    }

    private static var currentAPNsEnvironment: String {
        #if DEBUG
        return "sandbox"
        #else
        return "production"
        #endif
    }
}
#endif
