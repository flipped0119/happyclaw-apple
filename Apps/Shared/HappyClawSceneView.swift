import SwiftUI
import HappyClawFeatures

/// SwiftUI instantiates this State once per WindowGroup scene.
struct HappyClawSceneView: View {
    @State private var store: AppStore
    @Environment(\.scenePhase) private var phase
    init(sharedStore: AppStore) { _store = State(initialValue: sharedStore.makeWindowStore()) }
    var body: some View {
        HappyClawRootView(store: store)
            .focusedSceneValue(\.happyClawWindowStore, store)
            .onAppear { HappyClawIntentRouter.store = store }
            .onChange(of: phase) { _, phase in
                if phase == .active { HappyClawIntentRouter.store = store }
            }
            #if os(iOS)
            .task(id: store.systemActivityStates) { await LiveActivityCoordinator.shared.reconcile(store: store, allowStart: phase == .active) }
            .task(id: store.liveActivitiesEnabled) { await LiveActivityCoordinator.shared.reconcile(store: store, allowStart: phase == .active) }
            .task(id: store.appearance) { await LiveActivityCoordinator.shared.reconcile(store: store, allowStart: phase == .active) }
            .task(id: phase) {
                await LiveActivityCoordinator.shared.reconcile(store: store, allowStart: phase == .active)
                // Only a foreground heartbeat. Suspension stops this task's opportunity to run.
                while phase == .active, !Task.isCancelled {
                    let nextExpiry = store.nextFleetExpirationInterval() ?? 30
                    let delay = min(30, max(1, nextExpiry))
                    do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                    await LiveActivityCoordinator.shared.reconcile(store: store, allowStart: phase == .active)
                }
            }
            .task(id: store.systemIdentityGeneration) { await LiveActivityCoordinator.shared.reconcile(store: store, allowStart: phase == .active) }
            #endif
    }
}
