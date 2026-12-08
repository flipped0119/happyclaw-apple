import Foundation
import SwiftUI
import HappyClawCore
import HappyClawFeatures
import HappyClawSession

/// The single sanctioned `@Environment(\.scenePhase)` reader in the repository (RFC-0001 #109 / #140).
/// Propagates `HCScenePhase` through SwiftUI's environment (`\.hcScenePhase`) so downstream UI-only
/// observers (App Lock privacy cover, chat scroll anchor capture) receive same-frame phase updates
/// without declaring redundant `@Environment(\.scenePhase)` hooks.
struct HappyClawScenePhaseObserver<Content: View>: View {
    @Environment(\.scenePhase) private var phase
    @ViewBuilder let content: (ScenePhase) -> Content

    var body: some View {
        content(phase)
            .environment(\.hcScenePhase, HCScenePhase(phase))
    }
}

/// One main WindowGroup scene backed by `AppEnvironment` → `AccountSession` → `SceneSession`.
struct HappyClawSceneView: View {
    let environment: AppEnvironment

    var body: some View {
        HappyClawScenePhaseObserver { phase in
            #if DEBUG
            DebugSceneRebuild(phase: phase) {
                HappyClawWindowContent(environment: environment, phase: phase)
            }
            #else
            HappyClawWindowContent(environment: environment, phase: phase)
            #endif
        }
    }
}

/// Non-main auxiliary scene wrapper (for example, macOS Settings `⌘,`) that shares the single
/// `scenePhase` bridge and registers with `isMainWindow: false` so chat deep links never route to it.
struct HappyClawAuxiliarySceneView<Content: View>: View {
    let environment: AppEnvironment
    @ViewBuilder let content: () -> Content

    var body: some View {
        HappyClawScenePhaseObserver { phase in
            HappyClawAuxiliaryWindowContent(environment: environment, phase: phase, content: content)
        }
    }
}

/// SwiftUI instantiates this `@State` once per scene, and again whenever the system rebuilds a
/// discarded scene's UI. Every window gets its own lightweight `SceneSession` while sharing the
/// single `AccountSession` (and its one `AppStore`) on `AppEnvironment` — zero `makeWindowStore()` clones.
private struct HappyClawWindowContent: View {
    let environment: AppEnvironment
    let phase: ScenePhase
    @State private var sceneSession: SceneSession

    init(environment: AppEnvironment, phase: ScenePhase) {
        self.environment = environment
        self.phase = phase
        _sceneSession = State(initialValue: environment.makeSceneSession(isMainWindow: true))
    }

    var body: some View {
        let store = environment.activeStore
        HappyClawRootView(store: store)
            .id(environment.rootSubtreeID)
            .environment(environment)
            .environment(sceneSession)
            .focusedSceneValue(\.happyClawSceneSession, sceneSession)
            .focusedSceneValue(\.happyClawWindowStore, store)
            .onChange(of: phase, initial: true) { _, newPhase in
                sceneSession.updatePhase(HCScenePhase(newPhase))
            }
            .onDisappear {
                sceneSession.disconnect()
            }
            #if DEBUG
            .overlay(alignment: .topLeading) {
                ResumeCountProbe(controller: store.resume, scene: sceneSession.id.rawValue)
            }
            #endif
    }
}

private struct HappyClawAuxiliaryWindowContent<Content: View>: View {
    let environment: AppEnvironment
    let phase: ScenePhase
    @State private var sceneSession: SceneSession
    @ViewBuilder let content: () -> Content

    init(environment: AppEnvironment, phase: ScenePhase, @ViewBuilder content: @escaping () -> Content) {
        self.environment = environment
        self.phase = phase
        self.content = content
        _sceneSession = State(initialValue: environment.makeSceneSession(isMainWindow: false))
    }

    var body: some View {
        content()
            .environment(environment)
            .environment(sceneSession)
            .onChange(of: phase, initial: true) { _, newPhase in
                sceneSession.updatePhase(HCScenePhase(newPhase))
            }
            .onDisappear {
                sceneSession.disconnect()
            }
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

/// `--debug-rebuild-scene-after-background`: on the way back from the background, throw away the
/// scene's whole view tree, `SceneSession` included, and build it again in the same window, which
/// is what the app sees when the system reconnects a scene it discarded in the background while
/// the process lived on.
private struct DebugSceneRebuild<Content: View>: View {
    static var launchArgument: String { "--debug-rebuild-scene-after-background" }
    let phase: ScenePhase
    @ViewBuilder let content: () -> Content
    @State private var generation = 0
    @State private var wasBackgrounded = false

    var body: some View {
        content()
            .id(generation)
            .onChange(of: phase) { _, newPhase in
                guard ProcessInfo.processInfo.arguments.contains(Self.launchArgument) else { return }
                switch newPhase {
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
