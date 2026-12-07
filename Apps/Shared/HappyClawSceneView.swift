import Foundation
import SwiftUI
import HappyClawCore
import HappyClawFeatures

#if os(iOS)
private struct LiveActivityTrigger: Equatable {
    let activityStates: [HCActivitySession]
    let liveActivitiesEnabled: Bool
    let appearance: AppearancePreferences
    let identityGeneration: UUID
    let connectionState: AppStore.ConnectionState
    let isActive: Bool
}
#endif

/// Mounts one scene for the current account session. Replacing the session (sign-in, sign-out,
/// expired login, demo) changes its id, so the scene and its window store are rebuilt for the new
/// session instead of being reset in place.
struct HappyClawSessionScene: View {
    let environment: AppEnvironment

    var body: some View {
        if let owner = environment.currentSession.owner {
            HappyClawSceneView(sharedStore: owner).id(environment.currentSession.id)
        }
    }
}

/// SwiftUI instantiates this State once per WindowGroup scene.
struct HappyClawSceneView: View {
    @State private var store: AppStore
    @Environment(\.scenePhase) private var phase
    init(sharedStore: AppStore) { _store = State(initialValue: sharedStore.makeWindowStore()) }

    #if os(iOS)
    private var liveActivityTrigger: LiveActivityTrigger {
        LiveActivityTrigger(
            activityStates: store.systemActivityStates,
            liveActivitiesEnabled: store.liveActivitiesEnabled,
            appearance: store.appearance,
            identityGeneration: store.systemIdentityGeneration,
            connectionState: store.connectionState,
            isActive: phase == .active
        )
    }
    #endif

    var body: some View {
        HappyClawRootView(store: store)
            .focusedSceneValue(\.happyClawWindowStore, store)
            .onAppear { HappyClawIntentRouter.store = store }
            .onChange(of: phase) { _, phase in
                if phase == .active { HappyClawIntentRouter.store = store }
            }
            #if os(iOS)
            .task(id: liveActivityTrigger) {
                await LiveActivityCoordinator.shared.reconcile(store: store, allowStart: phase == .active)
            }
            .task(id: phase) {
                // Only a foreground heartbeat. Suspension stops this task's opportunity to run.
                while phase == .active, !Task.isCancelled {
                    let nextExpiry = store.nextFleetExpirationInterval() ?? 30
                    let delay = min(30, max(1, nextExpiry))
                    do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                    await LiveActivityCoordinator.shared.reconcile(store: store, allowStart: phase == .active)
                }
            }
            #endif
    }
}
