import Foundation
import HappyClawCore
import HappyClawDiagnostics
import HappyClawFeatureSupport
import HappyClawKit
import HappyClawSession

public enum IntentRouteOutcome: Equatable, Sendable {
    case succeeded, appLocked, unavailable
}

@MainActor
extension AppEnvironment {
    public func executeIntentRoute(
        _ route: HCSystemRoute,
        send: Bool = false,
        appLock: AppLockCoordinator? = nil,
        expectedAccountID: AccountSessionID? = nil,
        expectedIdentityGeneration: UUID? = nil,
        requireRestoredSession: Bool = false,
        trigger: HCSystemRouteTrigger? = nil,
        maxWaitIterations: Int = 100,
        waitStep: @MainActor () async throws -> Void = { try await Task.sleep(for: .milliseconds(100)) }
    ) async -> IntentRouteOutcome {
        let lock = appLock ?? .shared
        guard !lock.effectiveIsLocked else { return .appLocked }
        let waitingForDeferredRestore = (requireRestoredSession && expectedAccountID == nil)
            || (expectedAccountID == nil && currentSession == nil && awaitingProtectedData)
        var boundAccountID: AccountSessionID? = waitingForDeferredRestore ? nil : (expectedAccountID ?? currentSession?.id)
        let boundIdentityGeneration: UUID?
        if let expectedIdentityGeneration {
            boundIdentityGeneration = expectedIdentityGeneration
        } else if let initial = currentSession, initial.state != .restoring,
           case .connected = initial.store.connectionState, initial.ownershipState != .unverifiedRestoring {
            boundIdentityGeneration = initial.identityGeneration
        } else {
            // Ownership verification during restoration may rotate the generation of this account.
            boundIdentityGeneration = nil
        }
        var remaining = maxWaitIterations

        // Re-enter at the checks after every suspension, including the last allowed step.
        while true {
            guard !lock.effectiveIsLocked else { return .appLocked }
            guard !Task.isCancelled, boundAccountID == nil || currentSession?.id == boundAccountID else {
                return .unavailable
            }
            if let session = currentSession {
                if waitingForDeferredRestore, boundAccountID == nil, session.id != restoredAccountSessionID {
                    return .unavailable
                }
                guard !session.isClosed,
                      boundIdentityGeneration == nil || session.identityGeneration == boundIdentityGeneration else {
                    return .unavailable
                }
                boundAccountID = session.id
                let store = session.store
                let verifying = store.persistsSessionState && session.ownershipState == .unverifiedRestoring
                    && (store.ownership.verification != nil || session.isMountingLocalStore)
                if session.state != .restoring && store.connectionState != .authenticating && !verifying {
                    break
                }
            } else if !awaitingProtectedData {
                return .unavailable
            }
            guard remaining > 0 else { return .unavailable }
            remaining -= 1
            do {
                try await waitStep()
            } catch {
                return lock.effectiveIsLocked ? .appLocked : .unavailable
            }
        }

        let succeeded = await routeSystemActionForIntent(
            route, send: send, appLock: lock, expectedAccountID: boundAccountID,
            expectedIdentityGeneration: boundIdentityGeneration ?? currentSession?.identityGeneration,
            trigger: trigger ?? .trustedAppIntent(now: now())
        )
        if succeeded { return .succeeded }
        return lock.effectiveIsLocked ? .appLocked : .unavailable
    }

    /// Routes an App Intent, Spotlight, ControlWidget, or URL system action via `SceneRegistry.resolveTargetScene(for:)`.
    @discardableResult
    public func routeSystemAction(
        _ route: HCSystemRoute,
        send: Bool = false,
        appLock: AppLockCoordinator? = nil,
        expectedAccountID: AccountSessionID? = nil,
        expectedIdentityGeneration: UUID? = nil,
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
        if let expectedIdentityGeneration, currentSession?.identityGeneration != expectedIdentityGeneration {
            return false
        }
        guard currentSession?.isClosed != true else { return false }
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
        guard let session = currentSession else {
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
            guard scene.accountSession === session else { return false }
            let skipFetch = targetSessionKey.map { session.isSessionContentLoadOrResyncInFlight(for: $0) } ?? false
            return await scene.applySystemRoute(
                route,
                send: send,
                appLock: lock,
                expectedAccountID: session.id,
                expectedIdentityGeneration: session.identityGeneration,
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
        return await SystemIntegrationCoordinator.performSystemRoute(
            route, send: true, appLock: lock, expectedAccountID: session.id,
            expectedIdentityGeneration: session.identityGeneration, on: session.store
        )
    }

    /// App Intent / ControlWidget entry point: returns `true` when `routeSystemAction` succeeded
    /// immediately OR legitimately deferred a non-send route into `SceneRegistry` while an
    /// authenticated `.connected` cold-launch session awaits its first `.active` scene.
    @discardableResult
    public func routeSystemActionForIntent(
        _ route: HCSystemRoute,
        send: Bool = false,
        appLock: AppLockCoordinator? = nil,
        expectedAccountID: AccountSessionID? = nil,
        expectedIdentityGeneration: UUID? = nil,
        trigger: HCSystemRouteTrigger? = nil
    ) async -> Bool {
        if await routeSystemAction(
            route, send: send, appLock: appLock, expectedAccountID: expectedAccountID,
            expectedIdentityGeneration: expectedIdentityGeneration, trigger: trigger
        ) {
            return true
        }
        guard !send, !(appLock ?? .shared).effectiveIsLocked,
              let session = currentSession,
              expectedAccountID == nil || session.id == expectedAccountID,
              expectedIdentityGeneration == nil || session.identityGeneration == expectedIdentityGeneration,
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
