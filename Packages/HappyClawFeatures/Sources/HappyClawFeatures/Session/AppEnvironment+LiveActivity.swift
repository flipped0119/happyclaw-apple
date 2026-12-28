import Foundation
import HappyClawCore
import HappyClawDiagnostics
import HappyClawFeatureSupport
import HappyClawKit
import HappyClawSession
import os

/// Pure `Sendable` silent-push payload parsed synchronously inside `UIApplicationDelegate`
/// before crossing any actor boundary (RFC-0002 §2.2 / §4.3).
public struct HCSilentPushSignal: Equatable, Sendable {
    public let kind: String
    public let accountHash: String
    public let syncRev: Int64

    public init(kind: String, accountHash: String, syncRev: Int64) {
        self.kind = kind
        self.accountHash = accountHash
        self.syncRev = syncRev
    }

    /// Parses `{ aps: { content-available: 1 }, hcBackgroundSync, accountHash, syncRev }` safely.
    /// Rejects non-background notifications (`content-available == 0`), missing fields, and negative `syncRev`.
    nonisolated public static func parse(userInfo: [AnyHashable: Any]) -> HCSilentPushSignal? {
        if let aps = userInfo["aps"] as? [AnyHashable: Any],
           let rawContentAvailable = aps["content-available"] {
            if let boolVal = rawContentAvailable as? Bool, !boolVal {
                return nil
            }
            if let num = rawContentAvailable as? NSNumber, num.intValue == 0 {
                return nil
            }
        }
        guard let rawKind = userInfo["hcBackgroundSync"] as? String else { return nil }
        let kind = rawKind.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !kind.isEmpty else { return nil }

        guard let rawAccountHash = userInfo["accountHash"] as? String else { return nil }
        let accountHash = rawAccountHash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !accountHash.isEmpty else { return nil }

        guard let syncRev = parseNonNegativeInt64(userInfo["syncRev"]) else { return nil }
        return HCSilentPushSignal(kind: kind, accountHash: accountHash, syncRev: syncRev)
    }

    nonisolated private static func parseNonNegativeInt64(_ raw: Any?) -> Int64? {
        guard let raw else { return nil }
        if let num = raw as? NSNumber {
            // Reject bridged booleans via CFBoolean type ID check.
            if CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
            let val = num.int64Value
            return val >= 0 ? val : nil
        }
        if let intVal = raw as? Int64 { return intVal >= 0 ? intVal : nil }
        if let intVal = raw as? Int { return intVal >= 0 ? Int64(intVal) : nil }
        if let text = raw as? String,
           let parsed = Int64(text.trimmingCharacters(in: .whitespacesAndNewlines)),
           parsed >= 0 {
            return parsed
        }
        return nil
    }
}

/// Platform-neutral background fetch outcome mapped to `UIBackgroundFetchResult` in `HappyClawAppDelegate`.
public enum HCSilentPushRefreshOutcome: Equatable, Sendable {
    case newData
    case noData
    case failed
}

/// Host-app factory creating the iOS `LiveActivityCoordinator` (`ActivityKit` stays isolated in `Apps/iOS`).
public typealias HCLiveActivityCoordinatorFactory = @MainActor (AccountSession, APNsDevicePolicyCoordinator) -> any AccountSessionLiveActivityHook

/// Per-`AppEnvironment` wiring state for RFC-0002 device binding, per-session transport generation
/// isolation, and Live Activity coordinator injection.
@MainActor
final class AppEnvironmentLiveActivityWiring {
    let transportProvider = MutableDeviceBindingSnapshotProvider(initialGeneration: 1)
    var forceEnableDevicePolicyWiring: Bool = false
    var bindingStoreOverride: (any APNsBindingRecordStoring)?
    var appLockOverride: AppLockCoordinator?
    var privacyGateCacheOverride: HCFleetLocalPrivacyGateCache?
    var snapshotStoreProviderOverride: (@Sendable () -> HCSystemSnapshotStore?)?
    var reloadWidgetTimelinesOverride: (@MainActor () -> Void)?
    var activeInstanceIDsProviderOverride: (@MainActor () -> [String])?
    var coordinatorFactoryOverride: HCLiveActivityCoordinatorFactory?

    static var defaultCoordinatorFactory: HCLiveActivityCoordinatorFactory?
    static var defaultActiveInstanceIDsProvider: (@MainActor () -> [String])?
}

@MainActor
extension AppEnvironment {
    private static let silentPushSyncRevKeyPrefix = "hc.silentPush.lastSyncRev."

    /// Registers the host iOS app's `LiveActivityCoordinator` factory and active-instance enumerator
    /// prior to constructing `AppEnvironment` so cold-start session restoration receives the coordinator
    /// immediately (RFC-0002 §3.3 / §7.3).
    public static func registerDefaultLiveActivityHost(
        activeInstanceIDsProvider: (@MainActor () -> [String])? = nil,
        coordinatorFactory: HCLiveActivityCoordinatorFactory?
    ) {
        AppEnvironmentLiveActivityWiring.defaultActiveInstanceIDsProvider = activeInstanceIDsProvider
        AppEnvironmentLiveActivityWiring.defaultCoordinatorFactory = coordinatorFactory
    }

    /// Configures per-environment isolated Live Activity / device-policy wiring (used in unit tests
    /// and optional host overrides without mutating global static state).
    func configureLiveActivityWiring(
        bindingStore: (any APNsBindingRecordStoring)? = nil,
        appLock: AppLockCoordinator? = nil,
        privacyGateCache: HCFleetLocalPrivacyGateCache? = nil,
        snapshotStoreProvider: (@Sendable () -> HCSystemSnapshotStore?)? = nil,
        reloadWidgetTimelines: (@MainActor () -> Void)? = nil,
        activeInstanceIDsProvider: (@MainActor () -> [String])? = nil,
        coordinatorFactory: HCLiveActivityCoordinatorFactory? = nil
    ) {
        liveActivityWiring.forceEnableDevicePolicyWiring = true
        liveActivityWiring.bindingStoreOverride = bindingStore
        liveActivityWiring.appLockOverride = appLock
        liveActivityWiring.privacyGateCacheOverride = privacyGateCache
        liveActivityWiring.snapshotStoreProviderOverride = snapshotStoreProvider
        liveActivityWiring.reloadWidgetTimelinesOverride = reloadWidgetTimelines
        liveActivityWiring.activeInstanceIDsProviderOverride = activeInstanceIDsProvider
        liveActivityWiring.coordinatorFactoryOverride = coordinatorFactory
    }

    /// Wraps persistent session transports with:
    /// 1. A per-session monotonic `sessionGeneration`-bound `DeviceBoundEventTransport` (preventing
    ///    stale sessions from attaching device credentials on same-origin WS reconnects).
    /// 2. An HTTP `DeviceSecretRedirectDelegate` bound to the session's normalized `authorizedBaseURL`
    ///    (blocking cross-origin / downgrade / out-of-basePath redirects on device-secret requests).
    func makeSessionBoundTransports(
        base: HappyClawTransports,
        serverURL: String
    ) -> (transports: HappyClawTransports, generation: UInt64?) {
        guard base.persistsState else {
            return (base, nil)
        }
        let generation = liveActivityWiring.transportProvider.advanceGeneration()
        let normalized = ServerURLPolicy.normalize(serverURL)
        let authorizedURL = normalized.isEmpty ? nil : URL(string: normalized)

        let wrappedHTTP: any HTTPTransport
        if let urlHTTP = base.http as? URLSessionHTTPTransport {
            let resolvedBase = authorizedURL ?? urlHTTP.authorizedBaseURL
            // Pass `redirectDelegate: nil` so `URLSessionHTTPTransport.send(_:)` allocates an isolated
            // `DeviceSecretRedirectDelegate(authorizedBaseURL: resolvedBase)` per concurrent request.
            wrappedHTTP = URLSessionHTTPTransport(
                session: urlHTTP.session,
                authorizedBaseURL: resolvedBase,
                redirectDelegate: nil
            )
        } else {
            wrappedHTTP = base.http
        }

        let baseEvents: any EventTransport = (base.events as? DeviceBoundEventTransport)?.base ?? base.events
        let wrappedEvents: any EventTransport
        if let authorizedURL {
            wrappedEvents = DeviceBoundEventTransport(
                base: baseEvents,
                provider: liveActivityWiring.transportProvider,
                expectedSessionGeneration: generation,
                authorizedBaseURL: authorizedURL
            )
        } else {
            wrappedEvents = baseEvents
        }

        let transports = HappyClawTransports(
            http: wrappedHTTP,
            events: wrappedEvents,
            enableResponseCacheByDefault: base.enableResponseCacheByDefault,
            persistsState: base.persistsState
        )
        return (transports, generation)
    }

    /// Rebinds live `URLSessionHTTPTransport` clients created during signed-out login onto the new
    /// session's authorized-baseURL `DeviceSecretRedirectDelegate` transport while preserving custom
    /// test transports (`StubHTTPTransport` / `ClosureHTTPTransport`) untouched.
    func makeSessionBoundAPIClient(
        from providedClient: HappyClawAPIClient,
        for session: AccountSession,
        url: URL,
        token: String
    ) -> HappyClawAPIClient {
        guard session.transports.persistsState,
              session.transports.http is URLSessionHTTPTransport else {
            return providedClient
        }
        return session.store.makeAPIClient(baseURL: url, sessionToken: token)
    }

    /// Mounts `APNsDevicePolicyCoordinator`, the host `LiveActivityCoordinator` (when registered),
    /// and the authenticated-readiness activation hook onto a persistent `AccountSession`.
    func attachLiveActivityCoordinators(
        to session: AccountSession,
        sessionGeneration: UInt64?,
        wireSystemServices: Bool
    ) {
        guard !session.isEphemeral,
              let generation = sessionGeneration,
              wireSystemServices || liveActivityWiring.forceEnableDevicePolicyWiring else {
            return
        }
        let policyCoordinator = APNsDevicePolicyCoordinator(
            session: session,
            bindingStore: liveActivityWiring.bindingStoreOverride ?? APNsBindingKeychainStore(),
            transportProvider: liveActivityWiring.transportProvider,
            expectedSessionGeneration: generation,
            appLock: liveActivityWiring.appLockOverride ?? .shared,
            preferences: preferences,
            privacyGateCache: liveActivityWiring.privacyGateCacheOverride ?? .shared,
            snapshotStoreProvider: liveActivityWiring.snapshotStoreProviderOverride ?? HCSystemSnapshotStore.configured,
            reloadWidgetTimelines: liveActivityWiring.reloadWidgetTimelinesOverride,
            now: now,
            activeInstanceIDsProvider: liveActivityWiring.activeInstanceIDsProviderOverride
                ?? AppEnvironmentLiveActivityWiring.defaultActiveInstanceIDsProvider
        )
        session.devicePolicyCoordinator = policyCoordinator

        let factory = liveActivityWiring.coordinatorFactoryOverride
            ?? AppEnvironmentLiveActivityWiring.defaultCoordinatorFactory
        if let factory {
            session.liveActivityCoordinator = factory(session, policyCoordinator)
        }

        session.onAuthenticatedReady = { [weak session, weak policyCoordinator] event in
            guard let session, !session.isClosed, !event.isEphemeral, let policyCoordinator else { return }
            session.taskScope.spawnKeyed("apns.device-policy.activate") {
                await policyCoordinator.activateIfAuthenticated(reason: event.reason)
            }
        }
    }

    /// Triggers the five-state activation flow when an interactive sign-in commits a live session.
    func notifySessionAuthenticatedReady(
        _ session: AccountSession,
        reason: AccountSessionAuthReadinessReason,
        userID: String?
    ) {
        guard currentSession === session, !session.isClosed else { return }
        session.notifyAuthenticatedReady(reason: reason, userID: userID)
    }

    /// Retries five-state activation after network recovery if a previous attempt stayed incomplete.
    func retryLiveActivityActivationIfNeeded() {
        guard let session = currentSession,
              !session.isClosed,
              !session.isEphemeral,
              session.state == .live,
              case .connected = session.store.connectionState,
              let policyHook = session.devicePolicyCoordinator else {
            return
        }
        switch policyHook.activationState {
        case .created, .authenticated, .bound, .policyApplied:
            session.taskScope.spawnKeyed("apns.device-policy.activate") {
                await policyHook.activateIfAuthenticated(reason: .restoredLive)
            }
        case .registered:
            if let policyCoordinator = policyHook as? APNsDevicePolicyCoordinator,
               policyCoordinator.pendingPolicySync {
                session.taskScope.spawnKeyed("apns.device-policy.sync-pending") {
                    await policyCoordinator.syncPrivacyPolicyIfNeeded(reason: "network_recovered")
                }
            }
        case .legacyConfirmed, .revoked:
            break
        }
    }

    // MARK: - iOS Background Silent Push Refresh (RFC-0002 §4.3)

    /// Executes a deadline-bounded (`<= 20s`) background silent-push widget/fleet refresh.
    /// - Reuses `restoreSavedAccountSession()` Keychain readability semantics (`awaitingProtectedData`).
    /// - Verifies `accountHash` match and `AccountSession.id` stability immediately before writing to disk.
    /// - Persists `syncRev` ONLY after both server fetch and App Group snapshot write succeed.
    public func handleSilentPushSignal(
        _ signal: HCSilentPushSignal,
        deadline: Duration = .seconds(20),
        snapshotStoreProvider: @escaping @Sendable () -> HCSystemSnapshotStore? = HCSystemSnapshotStore.configured,
        reloadWidgetKinds: (@MainActor @Sendable (Set<String>) -> Void)? = nil
    ) async -> HCSilentPushRefreshOutcome {
        guard signal.kind == "widgets" else { return .noData }
        let cappedDeadline: Duration = deadline < .seconds(20) ? deadline : .seconds(20)
        let gate = OutcomeContinuationGate<HCSilentPushRefreshOutcome>()
        let workTask = Task<Void, Never> { @MainActor [weak self] in
            let outcome: HCSilentPushRefreshOutcome
            if let self {
                outcome = await self.executeSilentPushRefresh(
                    signal,
                    snapshotStoreProvider: snapshotStoreProvider,
                    reloadWidgetKinds: reloadWidgetKinds
                )
            } else {
                outcome = .noData
            }
            gate.finish(outcome)
        }
        let timerTask = Task<Void, Never> {
            do {
                try await Task.sleep(for: cappedDeadline)
                workTask.cancel()
                gate.finish(.failed)
            } catch {
                // Cancelled once workTask completes in time.
            }
        }
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                gate.attach(continuation)
            }
        } onCancel: {
            workTask.cancel()
            timerTask.cancel()
            gate.finish(.failed)
        }
        timerTask.cancel()
        if result == .failed {
            workTask.cancel()
        }
        return result
    }

    func lastCommittedSilentPushSyncRev(for accountHash: String) -> Int64? {
        let key = Self.silentPushSyncRevKeyPrefix + accountHash.lowercased()
        guard let num = userDefaults.object(forKey: key) as? NSNumber else { return nil }
        return num.int64Value
    }

    private func commitSilentPushSyncRev(_ syncRev: Int64, for accountHash: String) {
        let key = Self.silentPushSyncRevKeyPrefix + accountHash.lowercased()
        userDefaults.set(NSNumber(value: syncRev), forKey: key)
    }

    private func executeSilentPushRefresh(
        _ signal: HCSilentPushSignal,
        snapshotStoreProvider: @escaping @Sendable () -> HCSystemSnapshotStore?,
        reloadWidgetKinds: (@MainActor @Sendable (Set<String>) -> Void)?
    ) async -> HCSilentPushRefreshOutcome {
        if currentSession == nil && initialRestoreTask == nil {
            _ = restoreSavedAccountSession()
        }
        if awaitingProtectedData {
            return .noData
        }
        if let restoreTask = initialRestoreTask {
            let completed = await Self.awaitCancellableTask(restoreTask)
            guard completed, !Task.isCancelled else { return .failed }
        }
        guard !Task.isCancelled,
              let session = currentSession,
              !session.isClosed,
              !session.isEphemeral,
              case .connected = session.store.connectionState else {
            return .noData
        }

        let capturedSessionID = session.id
        guard let resolvedHash = resolveAccountHash(for: session),
              resolvedHash == signal.accountHash else {
            return .noData
        }
        if let committed = lastCommittedSilentPushSyncRev(for: resolvedHash),
           signal.syncRev <= committed {
            return .noData
        }

        let outcome = await InboxWorkflowCoordinator.refreshInboxWithOutcome(store: session.store)
        guard !Task.isCancelled else { return .failed }

        if let liveActivityHook = session.liveActivityCoordinator,
           currentSession === session,
           session.id == capturedSessionID,
           !session.isClosed {
            await liveActivityHook.handleFleetSignal(reason: "silent_push:\(signal.syncRev)")
        }
        guard !Task.isCancelled else { return .failed }

        switch outcome {
        case .fetchedFresh, .coalescedFresh:
            break
        case .reusedCache, .cancelled:
            return .noData
        case .partialFailure, .failed:
            return .failed
        }

        // Re-verify session identity right before writing to disk so an account switch never commits stale data.
        guard currentSession === session,
              session.id == capturedSessionID,
              !session.isClosed,
              !Task.isCancelled else {
            return .noData
        }

        SystemIntegrationCoordinator.noteStatusFreshness(for: session.store, at: now())
        let wroteSnapshot = SystemIntegrationCoordinator.publishSystemSnapshot(
            for: session.store,
            appLock: liveActivityWiring.appLockOverride ?? .shared,
            snapshotStoreProvider: snapshotStoreProvider,
            reloadWidgetTimelines: liveActivityWiring.reloadWidgetTimelinesOverride,
            reloadWidgetKinds: reloadWidgetKinds
        )
        guard wroteSnapshot,
              !Task.isCancelled,
              currentSession === session,
              session.id == capturedSessionID,
              !session.isClosed else {
            return .failed
        }

        commitSilentPushSyncRev(signal.syncRev, for: resolvedHash)
        return .newData
    }

    private func resolveAccountHash(for session: AccountSession) -> String? {
        if let policy = session.devicePolicyCoordinator as? APNsDevicePolicyCoordinator,
           let boundHash = policy.currentBindingIdentity?.accountHash,
           !boundHash.isEmpty {
            return boundHash
        }
        let rawServer = session.serverURL.isEmpty ? session.store.serverURLString : session.serverURL
        let normalized = ServerURLPolicy.normalize(rawServer)
        guard !normalized.isEmpty,
              let userId = session.store.currentUser?.id.trimmingCharacters(in: .whitespacesAndNewlines),
              !userId.isEmpty else {
            return nil
        }
        return APNsIdentityHashing.accountHash(normalizedServerURL: normalized, userId: userId)
    }

    private final class OutcomeContinuationGate<Value: Sendable>: @unchecked Sendable {
        private enum State {
            case pending
            case waiting(CheckedContinuation<Value, Never>)
            case done(Value)
        }
        private let lock = OSAllocatedUnfairLock<State>(initialState: .pending)

        func attach(_ continuation: CheckedContinuation<Value, Never>) {
            let immediate: Value? = lock.withLock { state in
                switch state {
                case .pending:
                    state = .waiting(continuation)
                    return nil
                case let .done(value):
                    return value
                case .waiting:
                    return nil
                }
            }
            if let immediate {
                continuation.resume(returning: immediate)
            }
        }

        func finish(_ value: Value) {
            let pending: CheckedContinuation<Value, Never>? = lock.withLock { state in
                switch state {
                case .pending:
                    state = .done(value)
                    return nil
                case let .waiting(cont):
                    state = .done(value)
                    return cont
                case .done:
                    return nil
                }
            }
            pending?.resume(returning: value)
        }
    }

    private static func awaitCancellableTask(_ task: Task<Void, Never>) async -> Bool {
        if Task.isCancelled { return false }
        let gate = OutcomeContinuationGate<Bool>()
        let waiter = Task {
            await task.value
            gate.finish(true)
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                gate.attach(continuation)
            }
        } onCancel: {
            waiter.cancel()
            gate.finish(false)
        }
    }
}
