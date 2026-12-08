import Foundation
import SwiftUI
import HappyClawCore
import HappyClawFeatures

/// SwiftUI instantiates this State once per WindowGroup scene.
///
/// This is the only place that reads `scenePhase` for sync: every scene reports its phase to
/// the one shared `AppResumeController`, which folds them into an app-level phase (#109).
struct HappyClawSceneView: View {
    @State private var store: AppStore
    @State private var sceneID = UUID()
    @Environment(\.scenePhase) private var phase
    init(sharedStore: AppStore) { _store = State(initialValue: sharedStore.makeWindowStore()) }

    var body: some View {
        HappyClawRootView(store: store)
            .focusedSceneValue(\.happyClawWindowStore, store)
            .onAppear { HappyClawIntentRouter.store = store }
            .onChange(of: phase, initial: true) { _, phase in
                if phase == .active { HappyClawIntentRouter.store = store }
                store.resume.update(scene: sceneID, phase: HCScenePhase(phase), window: store)
            }
            .onDisappear { store.resume.remove(scene: sceneID) }
            #if DEBUG
            .overlay(alignment: .topLeading) { ResumeCountProbe(controller: store.resume) }
            #endif
    }
}

#if DEBUG
/// UI tests read `resume-count` to prove one background trip runs exactly one resync (#109).
private struct ResumeCountProbe: View {
    let controller: AppResumeController
    var body: some View {
        if ProcessInfo.processInfo.arguments.contains("--demo-live-resume") {
            Color.clear.frame(width: 1, height: 1)
                .accessibilityElement()
                .accessibilityIdentifier("resume-count")
                .accessibilityValue("\(controller.resyncCount)")
                .allowsHitTesting(false)
        }
    }
}
#endif

private extension HCScenePhase {
    init(_ phase: ScenePhase) {
        switch phase {
        case .active: self = .active
        case .inactive: self = .inactive
        case .background: self = .background
        @unknown default: self = .inactive
        }
    }
}
