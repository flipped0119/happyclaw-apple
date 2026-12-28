import Foundation
import HappyClawCore
import HappyClawFeatureSupport
import HappyClawKit
import HappyClawSession
@preconcurrency import UserNotifications

/// Outcome of handling an interactive APNs work-item notification action (`HC_APPROVE_WORK_ITEM_V2` /
/// `HC_STOP_WORK_ITEM_V2`). Legacy `WORK_ITEM_APPROVAL` actions never perform silent writes and always
/// open work-item detail. Any precondition, version conflict (409), server downgrade (404/405), or
/// network failure routes to the work item's detail view instead of dropping the user's decision.
public enum WorkItemNotificationFallbackReason: Equatable, Sendable {
    case appLocked
    case signedOut
    case disconnected
    case offline
    case busy
    case notSent
    case legacyActionRequiresDetail
    case versionConflict(String)
    case unsupportedByServer
    case requestFailed(String)
}

public enum WorkItemNotificationActionOutcome: Equatable, Sendable {
    case succeeded(workItemId: String, approve: Bool)
    case fallbackToDetail(workItemId: String, reason: WorkItemNotificationFallbackReason)
}

@MainActor
extension AppEnvironment {
    /// Executes an interactive APNs work-item action (`APPROVE_WORK_ITEM` / `STOP_WORK_ITEM`)
    /// through the active `AccountSession`. On lock, signed-out, offline, or server error, falls
    /// back to opening the work item's detail screen so the user's decision is never lost.
    @discardableResult
    public func handlePushWorkItemAction(
        _ request: PushWorkItemActionRequest,
        appLock: AppLockCoordinator? = nil,
        postBackgroundFallbackNotification: (@MainActor (_ workItemId: String, _ title: String, _ body: String) async -> Void)? = nil
    ) async -> WorkItemNotificationActionOutcome {
        let lock = appLock ?? .shared
        let workItemId = request.workItemId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !workItemId.isEmpty else {
            return .fallbackToDetail(workItemId: request.workItemId, reason: .notSent)
        }
        let approve = request.kind == .approve
        let actionVerb = approve ? "批准" : "停止"
        let detailRoute = HCSystemRoute.workItem(id: workItemId)
        let notifyIfBackground: @MainActor (String) async -> Void = { [weak self] message in
            guard let self, !self.sceneRegistry.hasForegroundScene else { return }
            let title = "快捷\(actionVerb)未完成"
            if let poster = postBackgroundFallbackNotification {
                await poster(workItemId, title, message)
            } else {
                await Self.postLocalWorkItemFallbackNotification(workItemId: workItemId, title: title, body: message)
            }
        }

        guard !lock.effectiveIsLocked else {
            sceneRegistry.enqueuePendingRoute(detailRoute, accountSessionID: currentSession?.id)
            activeStore.schedulePendingAppLockDrain(on: lock)
            await notifyIfBackground("应用已锁定，轻点解锁并打开工作项详情继续\(actionVerb)。")
            return .fallbackToDetail(workItemId: workItemId, reason: .appLocked)
        }

        // Background APNs actions on cold launch can fire while saved-credential restore is still
        // in `.authenticating`. Await the in-flight restore before deciding disconnected.
        if let restoreTask = initialRestoreTask,
           let restoring = currentSession,
           !restoring.isClosed,
           case .authenticating = restoring.store.connectionState {
            await restoreTask.value
        }

        // Re-check App Lock after awaiting restore in case lock engaged while restoring.
        guard !lock.effectiveIsLocked else {
            sceneRegistry.enqueuePendingRoute(detailRoute, accountSessionID: currentSession?.id)
            activeStore.schedulePendingAppLockDrain(on: lock)
            await notifyIfBackground("应用已锁定，轻点解锁并打开工作项详情继续\(actionVerb)。")
            return .fallbackToDetail(workItemId: workItemId, reason: .appLocked)
        }

        guard let session = currentSession, !session.isClosed else {
            sceneRegistry.enqueuePendingRoute(detailRoute, accountSessionID: nil)
            await notifyIfBackground("当前未登录，轻点打开 HappyClaw 登录后处理该工作项。")
            return .fallbackToDetail(workItemId: workItemId, reason: .signedOut)
        }

        guard case .connected = session.store.connectionState else {
            sceneRegistry.enqueuePendingRoute(detailRoute, accountSessionID: session.id)
            session.store.showToast("尚未完成连接，已安排打开工作项详情")
            await notifyIfBackground("尚未完成服务器连接，轻点打开工作项详情重试。")
            return .fallbackToDetail(workItemId: workItemId, reason: .disconnected)
        }

        guard isNetworkSatisfied() else {
            _ = await routeSystemAction(detailRoute, send: false, appLock: lock, expectedAccountID: session.id)
            session.store.showToast("网络不可用，已打开工作项详情供稍后处理")
            await notifyIfBackground("当前网络不可用，轻点打开工作项详情稍后处理。")
            return .fallbackToDetail(workItemId: workItemId, reason: .offline)
        }

        // RFC-0002 §2.2: Legacy V1 `WORK_ITEM_APPROVAL` actions NEVER execute silent writes; open detail only.
        guard request.isVersionedV2 else {
            _ = await routeSystemAction(detailRoute, send: false, appLock: lock, expectedAccountID: session.id)
            session.store.showToast("已打开工作项详情以确认最新状态")
            await notifyIfBackground("请打开工作项详情确认后继续\(actionVerb)。")
            return .fallbackToDetail(workItemId: workItemId, reason: .legacyActionRequiresDetail)
        }

        // Cold-launch V2 notification actions may arrive after `initialRestoreTask` finishes `markLive()`
        // while `APNsDevicePolicyCoordinator` is still finishing `GET /status` + `POST /device-bind`.
        if let policyCoordinator = session.devicePolicyCoordinator as? APNsDevicePolicyCoordinator,
           policyCoordinator.currentBindingIdentity == nil {
            await policyCoordinator.ensureBoundIdentityForNotificationAction()
        }
        guard !lock.effectiveIsLocked else {
            sceneRegistry.enqueuePendingRoute(detailRoute, accountSessionID: currentSession?.id)
            activeStore.schedulePendingAppLockDrain(on: lock)
            await notifyIfBackground("应用已锁定，轻点解锁并打开工作项详情继续\(actionVerb)。")
            return .fallbackToDetail(workItemId: workItemId, reason: .appLocked)
        }
        guard !session.isClosed, currentSession === session else {
            if currentSession == nil {
                sceneRegistry.enqueuePendingRoute(detailRoute, accountSessionID: nil)
                await notifyIfBackground("登录会话已过期，轻点重新登录后打开该工作项。")
            }
            return .fallbackToDetail(workItemId: workItemId, reason: .notSent)
        }

        guard request.hasCompleteV2Payload,
              let expectedVersion = request.expectedVersion,
              let approvalToken = request.approvalToken,
              let accountHash = request.accountHash,
              let bindingTag = request.bindingTag,
              let policyCoordinator = session.devicePolicyCoordinator as? APNsDevicePolicyCoordinator,
              let identity = policyCoordinator.currentBindingIdentity,
              identity.accountHash == accountHash,
              identity.bindingTag == bindingTag else {
            _ = await routeSystemAction(detailRoute, send: false, appLock: lock, expectedAccountID: session.id)
            session.store.showToast("通知审批凭据已过期或不匹配，已打开工作项详情")
            await notifyIfBackground("审批通知已过期或绑定已变更，轻点打开工作项详情确认。")
            return .fallbackToDetail(workItemId: workItemId, reason: .versionConflict("invalid_or_mismatched_v2_payload"))
        }

        let endpointBody = WorkItemNotificationActionRequest(
            action: approve ? .approve : .stop,
            expectedVersion: expectedVersion,
            deviceId: identity.deviceId,
            bindingId: identity.bindingId,
            accountHash: accountHash,
            approvalToken: approvalToken
        )

        let outcome = await session.actOnWorkItemFromNotification(id: workItemId, request: endpointBody)
        guard !session.isClosed else {
            // Only preserve the detail route when the session expired/signed out (`currentSession == nil`).
            // If the user switched to another account (`currentSession !== session`), drop the stale
            // account's route so Account A's work item ID never leaks into Account B.
            if currentSession == nil {
                sceneRegistry.enqueuePendingRoute(detailRoute, accountSessionID: nil)
                await notifyIfBackground("登录会话已过期，轻点重新登录后打开该工作项。")
            }
            return .fallbackToDetail(workItemId: workItemId, reason: .notSent)
        }

        switch outcome {
        case .succeeded:
            session.store.showToast(approve ? "已批准工作项" : "已停止工作项")
            return .succeeded(workItemId: workItemId, approve: approve)
        case .busy:
            _ = await routeSystemAction(detailRoute, send: false, appLock: lock, expectedAccountID: session.id)
            session.store.showToast("该工作项正在处理其他请求，已打开详情")
            await notifyIfBackground("该工作项正在处理其他请求，轻点打开详情查看状态。")
            return .fallbackToDetail(workItemId: workItemId, reason: .busy)
        case .notSent:
            _ = await routeSystemAction(detailRoute, send: false, appLock: lock, expectedAccountID: session.id)
            session.store.showToast("操作未发送，已打开工作项详情")
            await notifyIfBackground("操作未能发送，轻点打开工作项详情重试。")
            return .fallbackToDetail(workItemId: workItemId, reason: .notSent)
        case let .conflict(_, message):
            _ = await routeSystemAction(detailRoute, send: false, appLock: lock, expectedAccountID: session.id)
            session.store.showToast("工作项状态已变更，已打开详情确认")
            await notifyIfBackground("工作项状态已更新或隐私策略收紧，轻点打开详情确认。")
            return .fallbackToDetail(workItemId: workItemId, reason: .versionConflict(message))
        case .unsupportedEndpoint:
            _ = await routeSystemAction(detailRoute, send: false, appLock: lock, expectedAccountID: session.id)
            session.store.showToast("当前服务端不支持版本化快捷审批，已打开工作项详情")
            await notifyIfBackground("当前服务端版本不支持通知快捷审批，轻点打开详情处理。")
            return .fallbackToDetail(workItemId: workItemId, reason: .unsupportedByServer)
        case let .failed(message):
            _ = await routeSystemAction(detailRoute, send: false, appLock: lock, expectedAccountID: session.id)
            let detail = message.trimmingCharacters(in: .whitespacesAndNewlines)
            let prefix = approve ? "快捷批准失败" : "快捷停止失败"
            let text = detail.isEmpty ? "\(prefix)，轻点打开工作项详情重试。" : "\(prefix)：\(detail)"
            session.store.showToast(detail.isEmpty ? "\(prefix)，已打开工作项详情" : "\(prefix)：\(detail)")
            await notifyIfBackground(text)
            return .fallbackToDetail(workItemId: workItemId, reason: .requestFailed(message))
        }
    }

    private static func postLocalWorkItemFallbackNotification(workItemId: String, title: String, body: String) async {
        guard UserNotificationCenterAvailability.isAvailable() else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo = ["workItemId": workItemId]
        let req = UNNotificationRequest(
            identifier: "happyclaw.workitem.fallback.\(workItemId)",
            content: content,
            trigger: nil
        )
        try? await UNUserNotificationCenter.current().add(req)
    }
}
