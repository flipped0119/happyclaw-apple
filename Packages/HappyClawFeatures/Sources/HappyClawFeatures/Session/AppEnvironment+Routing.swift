import Foundation
import HappyClawCore
import HappyClawDiagnostics
import HappyClawFeatureSupport
import HappyClawKit
import HappyClawSession

@MainActor
extension AppEnvironment {
    /// Routes an App Intent, Spotlight, ControlWidget, or URL system action via `SceneRegistry.resolveTargetScene(for:)`.
    @discardableResult
    public func routeSystemAction(
        _ route: HCSystemRoute,
        send: Bool = false,
        appLock: AppLockCoordinator? = nil,
        expectedAccountID: AccountSessionID? = nil,
        trigger: HCSystemRouteTrigger? = nil
    ) async -> Bool {
        let lock = appLock ?? .shared
        if let expectedAccountID, currentSession?.id != expectedAccountID {
            HCDiagnosticSink.record(
                category: .app,
                level: .warning,
                title: "Dropped system route for stale account session",
                detail: "expected=\(expectedAccountID) current=\(currentSession?.id.description ?? "nil")"
            )
            return false
        }
        let effectiveTrigger = sanitizedSystemRouteTrigger(trigger, for: currentSession?.id)
        guard !lock.effectiveIsLocked else {
            if !send {
                sceneRegistry.enqueuePendingRoute(
                    route,
                    accountSessionID: currentSession?.id,
                    trigger: effectiveTrigger
                )
                activeStore.schedulePendingAppLockDrain(on: lock)
            }
            return false
        }
        guard let session = currentSession, !session.isClosed else {
            if !send {
                sceneRegistry.enqueuePendingRoute(
                    route,
                    accountSessionID: nil,
                    trigger: effectiveTrigger
                )
            }
            return false
        }
        guard case .connected = session.store.connectionState else {
            if !send {
                sceneRegistry.enqueuePendingRoute(
                    route,
                    accountSessionID: session.id,
                    trigger: effectiveTrigger
                )
            }
            return false
        }

        let targetSessionKey: String? = {
            if case let .session(ws, sid) = route {
                return SessionAddress.runtimeJid(workspaceJid: ws, sessionId: sid)
            }
            return nil
        }()

        let resolution = sceneRegistry.resolveTargetScene(for: targetSessionKey)
        if let targetID = resolution.targetSceneID, let scene = sceneSession(for: targetID) {
            let skipFetch = session.isResyncInFlight && targetSessionKey != nil
            return await scene.applySystemRoute(
                route,
                send: send,
                appLock: lock,
                skipContentFetch: skipFetch,
                trigger: effectiveTrigger
            )
        }

        if !send {
            sceneRegistry.enqueuePendingRoute(
                route,
                accountSessionID: session.id,
                trigger: effectiveTrigger
            )
            return false
        }
        // Explicit send intents (e.g. Siri Shortcut) execute directly on the active AccountSession.
        return await session.store.performSystemRoute(route, send: true, appLock: lock)
    }

    /// App Intent / ControlWidget entry point: returns `true` when `routeSystemAction` succeeded
    /// immediately OR legitimately deferred a non-send route into `SceneRegistry` while an
    /// authenticated `.connected` cold-launch session awaits its first `.active` scene.
    @discardableResult
    public func routeSystemActionForIntent(
        _ route: HCSystemRoute,
        send: Bool = false,
        appLock: AppLockCoordinator? = nil,
        trigger: HCSystemRouteTrigger? = nil
    ) async -> Bool {
        if await routeSystemAction(route, send: send, appLock: appLock, trigger: trigger) {
            return true
        }
        guard !send,
              let session = currentSession,
              !session.isClosed,
              case .connected = session.store.connectionState,
              sceneRegistry.pendingRouteEntry(for: session.id)?.route == route else {
            return false
        }
        return true
    }

    private func sanitizedSystemRouteTrigger(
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
}
