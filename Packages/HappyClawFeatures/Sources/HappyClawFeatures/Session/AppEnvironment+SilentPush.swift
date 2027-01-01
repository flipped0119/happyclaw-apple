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
@MainActor
extension AppEnvironment {
    private static let silentPushSyncRevKeyPrefix = "hc.silentPush.lastSyncRev."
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

    func commitSilentPushSyncRev(_ syncRev: Int64, for accountHash: String) {
        let key = Self.silentPushSyncRevKeyPrefix + accountHash.lowercased()
        let merged = max(lastCommittedSilentPushSyncRev(for: accountHash) ?? 0, syncRev)
        userDefaults.set(NSNumber(value: merged), forKey: key)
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
            await liveActivityHook.refresh()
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

        // Re-verify session identity and monotonic revision right before writing to disk so an
        // account switch or faster concurrent silent push never commits stale data.
        guard currentSession === session,
              session.id == capturedSessionID,
              !session.isClosed,
              !Task.isCancelled else {
            return .noData
        }
        if let committed = lastCommittedSilentPushSyncRev(for: resolvedHash),
           signal.syncRev <= committed {
            return .noData
        }

        SystemIntegrationCoordinator.noteStatusFreshness(for: session.store, at: now())
        let wroteSnapshot = SystemIntegrationCoordinator.publishSystemSnapshot(
            for: session.store,
            appLock: .shared,
            snapshotStoreProvider: snapshotStoreProvider,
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

    func resolveAccountHash(for session: AccountSession) -> String? {
        if let liveHash = session.liveActivityCoordinator?.accountHash?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !liveHash.isEmpty {
            return liveHash
        }
        let rawServer = session.serverURL.isEmpty ? session.store.serverURLString : session.serverURL
        let normalized = ServerURLPolicy.normalize(rawServer)
        let rawUserId = session.store.currentUser?.id ?? session.store.sharedData.cachedAccountUserId
        guard !normalized.isEmpty,
              let userId = rawUserId?.trimmingCharacters(in: .whitespacesAndNewlines),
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
