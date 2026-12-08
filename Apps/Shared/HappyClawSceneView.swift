import Foundation
import SwiftUI
import HappyClawCore
import HappyClawFeatures

/// One WindowGroup scene.
struct HappyClawSceneView: View {
    let sharedStore: AppStore

    var body: some View {
        #if DEBUG
        DebugSceneRebuild { HappyClawWindowContent(sharedStore: sharedStore) }
        #else
        HappyClawWindowContent(sharedStore: sharedStore)
        #endif
    }
}

/// SwiftUI instantiates this State once per scene, and again whenever the system rebuilds a
/// discarded scene's UI.
///
/// This is the only place that reads `scenePhase` for sync: every scene reports its phase to
/// the one shared `AppResumeController`, which folds them into an app-level phase (#109).
private struct HappyClawWindowContent: View {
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
            .overlay(alignment: .topLeading) { ResumeCountProbe(controller: store.resume, scene: sceneID) }
            #endif
    }
}

#if DEBUG
/// UI tests read `resume-count` to prove one background trip runs exactly one resync (#109).
/// `scene-count` is how many distinct scenes this process has built, so a test can prove a
/// discarded scene really came back as a new one.
private struct ResumeCountProbe: View {
    @MainActor private static var scenesSeen: Set<UUID> = []
    let controller: AppResumeController
    let scene: UUID
    var body: some View {
        if ProcessInfo.processInfo.arguments.contains("--demo-live-resume") {
            let _ = Self.scenesSeen.insert(scene)
            Color.clear.frame(width: 1, height: 1)
                .accessibilityElement()
                .accessibilityIdentifier("resume-count")
                .accessibilityValue("\(controller.resyncCount)")
                .allowsHitTesting(false)
            Color.clear.frame(width: 1, height: 1)
                .accessibilityElement()
                .accessibilityIdentifier("scene-count")
                .accessibilityValue("\(Self.scenesSeen.count)")
                .allowsHitTesting(false)
        }
    }
}
#endif

#if DEBUG
/// `--debug-rebuild-scene-after-background`: on the way back from the background, throw away the
/// scene's whole view tree, window store included, and build it again in the same window, which
/// is what the app sees when the system reconnects a scene it discarded in the background while
/// the process lived on. The window and the system snapshot stay; everything this app builds for
/// the scene is new.
private struct DebugSceneRebuild<Content: View>: View {
    static var launchArgument: String { "--debug-rebuild-scene-after-background" }
    @ViewBuilder let content: () -> Content
    @Environment(\.scenePhase) private var phase
    @State private var generation = 0
    @State private var wasBackgrounded = false

    var body: some View {
        content()
            .id(generation)
            .onChange(of: phase) { _, phase in
                guard ProcessInfo.processInfo.arguments.contains(Self.launchArgument) else { return }
                switch phase {
                case .background: wasBackgrounded = true
                case .active where wasBackgrounded:
                    wasBackgrounded = false
                    generation += 1
                default: break
                }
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
