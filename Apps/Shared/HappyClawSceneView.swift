import Foundation
import SwiftUI
import HappyClawCore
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
    }
}
