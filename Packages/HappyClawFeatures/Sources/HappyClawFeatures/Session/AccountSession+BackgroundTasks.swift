import Foundation
import HappyClawCore
import HappyClawKit

@MainActor
public extension AccountSession {
    func handleSubagentStreamEvent(sessionKey: String, payload: StreamEventPayload) {
        guard !isClosed else { return }
        let nested = payload.parentToolUseId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let notification = payload.eventType == "task_notification"
            && payload.taskId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        guard nested || notification else { return }
        backgroundTasksStore.applySubagentStreamEvent(sessionKey: sessionKey, payload: payload)
    }

    /// Routes WebSocket frames relevant to SDK background tasks and connection freshness directly
    /// into `backgroundTasksStore` without touching the frozen `AppStore`.
    /// Returns `true` when the event was fully consumed by `backgroundTasksStore`.
    @discardableResult
    func handleBackgroundTasksSocketEvent(_ event: HappyClawSocketEvent) -> Bool {
        guard !isClosed else { return false }
        switch event {
        case let .streamEvent(chatJid, payload):
            // Tool lifecycle and notifications bypass EventRouter's high-frequency delta batch.
            let effectiveActive = store.activeRunIdBySessionKey[chatJid]
                ?? (store.reducerBySessionKey[chatJid]?.isStreaming == true ? store.sharedData.reducerOwnerRunIdBySessionKey[chatJid] : nil)
            if let runId = payload.runId, !runId.isEmpty,
               effectiveActive != runId,
               store.startedRunIdsBySessionKey[chatJid]?.contains(runId) == true {
                return false
            }
            handleSubagentStreamEvent(sessionKey: chatJid, payload: payload)
            return false
        case let .backgroundTasksUpdated(chatJid, agentId, tasks):
            backgroundTasksStore.applySocketUpdate(workspaceJid: chatJid, sessionId: agentId, tasks: tasks)
            return true
        case let .connected(resuming):
            backgroundTasksStore.markSocketConnected(resuming: resuming)
            return false
        case .disconnected:
            backgroundTasksStore.markSocketDisconnected()
            return false
        case let .resumed(_, gap):
            if gap {
                backgroundTasksStore.markAllStale()
            }
            return false
        default:
            return false
        }
    }

    /// Loads SDK background tasks for a session if stale (or when `force == true`), skipping
    /// guests and gracefully degrading on 404/unsupported servers.
    func loadBackgroundTasksIfStale(
        workspaceJid: String,
        sessionId: String,
        force: Bool = false
    ) async {
        guard taskScope.isActive, !isClosed else { return }
        guard store.currentUser?.role != "guest", let client = apiClient else { return }
        await backgroundTasksStore.loadIfStale(
            workspaceJid: workspaceJid,
            sessionId: sessionId,
            force: force
        ) { wsJid, sid in
            try await client.fetchBackgroundTasksOutcome(workspaceJid: wsJid, sessionId: sid)
        }
    }

    /// Refreshes visible sessions' SDK background tasks after reconnect / foreground resume.
    func refreshVisibleBackgroundTasks(keys: Set<String>, force: Bool = false) async {
        guard taskScope.isActive, !isClosed else { return }
        guard store.currentUser?.role != "guest", apiClient != nil else { return }
        let effectiveForce = force && !backgroundTasksStore.isEndpointUnsupported
        let targets: [(workspaceJid: String, sessionId: String)] = keys.sorted().compactMap { key in
            let (wsJid, sid) = SessionAddress.split(key)
            guard !wsJid.isEmpty, let sid, !sid.isEmpty else { return nil }
            return (wsJid, sid)
        }
        guard !targets.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            for target in targets {
                group.addTask { [weak self] in
                    await self?.loadBackgroundTasksIfStale(
                        workspaceJid: target.workspaceJid,
                        sessionId: target.sessionId,
                        force: effectiveForce
                    )
                }
            }
        }
    }

    /// Fetches the bounded UTF-8 tail output for a single SDK background task without exposing
    /// `apiClient` to Views.
    func fetchBackgroundTaskOutput(
        workspaceJid: String,
        sessionId: String,
        taskId: String
    ) async -> BackgroundTaskOutputFetchResult {
        guard taskScope.isActive, !isClosed, let client = apiClient else {
            return .unavailableInEnvironment
        }
        let userEpoch = store.sharedData.messageCacheUserEpoch
        let result: BackgroundTaskOutputFetchResult
        do {
            let tail = try await client.fetchBackgroundTaskOutput(
                workspaceJid: workspaceJid,
                sessionId: sessionId,
                taskId: taskId
            )
            result = tail.map(BackgroundTaskOutputFetchResult.available) ?? .unavailableInEnvironment
        } catch is CancellationError {
            return .cancelled
        } catch let error as URLError where error.code == .cancelled {
            return .cancelled
        } catch let error as HappyClawAPIError {
            if error.statusCode == 403 || error.statusCode == 404 || HappyClawAPIClient.isRouteMissing(error) {
                result = .unavailableInEnvironment
            } else {
                result = .failed(error.localizedDescription)
            }
        } catch {
            result = .failed(error.localizedDescription)
        }
        guard !isClosed, !Task.isCancelled, store.sharedData.messageCacheUserEpoch == userEpoch else {
            return .cancelled
        }
        return result
    }
}
