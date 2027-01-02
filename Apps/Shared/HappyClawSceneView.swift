import Foundation
import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDiagnostics
import HappyClawFeatures
import HappyClawKit
import HappyClawSession
import HappyClawFeatureSupport

/// The single sanctioned `@Environment(\.scenePhase)` reader in the repository (RFC-0001 #109 / #140).
/// Propagates `HCScenePhase` through SwiftUI's environment (`\.hcScenePhase`) so downstream UI-only
/// observers (App Lock privacy cover, chat scroll anchor capture, window session phase bridge)
/// receive same-frame phase updates without declaring redundant `@Environment(\.scenePhase)` hooks.
struct HappyClawScenePhaseObserver<Content: View>: View {
    @Environment(\.scenePhase) private var phase
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .environment(\.hcScenePhase, HCScenePhase(phase))
            // Hang reports name the scene transitions that preceded them.
            .onChange(of: phase) { _, new in HCPerf.mark("scene.phase", "\(new)") }
    }
}

/// One main WindowGroup scene backed by `AppEnvironment` → `AccountSession` → `SceneSession`.
struct HappyClawSceneView: View {
    let environment: AppEnvironment

    var body: some View {
        HappyClawScenePhaseObserver {
            #if DEBUG
            DebugSceneRebuild {
                HappyClawWindowContent(environment: environment)
            }
            #else
            HappyClawWindowContent(environment: environment)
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
        HappyClawScenePhaseObserver {
            HappyClawAuxiliaryWindowContent(environment: environment, content: content)
        }
    }
}

/// Holds one lazily materialized `SceneSession` inside `@State` so SwiftUI `init` re-evaluations
/// never allocate throwaway `SceneSession` instances or touch `AppEnvironment` before `body` runs.
@MainActor
private final class LazySceneSessionHolder {
    private var cached: SceneSession?

    func resolve(environment: AppEnvironment, isMainWindow: Bool) -> SceneSession {
        if let cached {
            return cached
        }
        let created = environment.makeSceneSession(isMainWindow: isMainWindow)
        cached = created
        return created
    }
}

private struct MainScenePhaseSideEffectModifier: ViewModifier {
    let sceneSession: SceneSession
    @Environment(\.hcScenePhase) private var phase
    @State private var wasInBackground = false

    func body(content: Content) -> some View {
        content
            .onChange(of: phase, initial: true) { _, newPhase in
                if newPhase == .active {
                    HCLaunchGuard.shared.sceneDidBecomeActive()
                    sceneSession.seedSelectionSynchronouslyIfPossible()
                } else {
                    HCLaunchGuard.shared.sceneDidLeaveForeground(toBackground: newPhase == .background)
                }
                let scope = sceneSession.timingScope
                let action = HCInteractionTimingPolicy.evaluateForegroundPhaseChange(
                    newPhase: newPhase,
                    wasInBackground: &wasInBackground,
                    isPending: HCInteractionTiming.isPending(.foregroundResume, scope: scope)
                )
                switch action {
                case .none:
                    break
                case .begin:
                    HCInteractionTiming.begin(.foregroundResume, scope: scope)
                case .beginAndEndAfterFirstFrame:
                    let token = HCInteractionTiming.begin(.foregroundResume, scope: scope)
                    HCInteractionTiming.endAfterFirstFrame(.foregroundResume, scope: scope, matchingToken: token)
                case .endAfterFirstFrame:
                    HCInteractionTiming.endAfterFirstFrame(.foregroundResume, scope: scope)
                case .cancel:
                    HCInteractionTiming.cancel(.foregroundResume, scope: scope)
                }
                sceneSession.updatePhase(newPhase)
            }
    }
}

private struct AuxiliaryScenePhaseSideEffectModifier: ViewModifier {
    let sceneSession: SceneSession
    @Environment(\.hcScenePhase) private var phase

    func body(content: Content) -> some View {
        content
            .onChange(of: phase, initial: true) { _, newPhase in
                sceneSession.updatePhase(newPhase)
            }
    }
}

/// Every window gets its own lightweight `SceneSession` while sharing the single `AccountSession`
/// (and its one `AppStore`) on `AppEnvironment` — zero `makeWindowStore()` clones.
private struct HappyClawWindowContent: View {
    let environment: AppEnvironment
    @State private var sessionHolder = LazySceneSessionHolder()

    var body: some View {
        let store = environment.activeStore
        let sceneSession = sessionHolder.resolve(environment: environment, isMainWindow: true)
        HappyClawRootView(store: store)
            .id(environment.rootSubtreeID)
            .environment(environment)
            .environment(sceneSession)
            .focusedSceneValue(\.happyClawSceneSession, sceneSession)
            .focusedSceneValue(\.happyClawWindowStore, store)
            .modifier(MainScenePhaseSideEffectModifier(sceneSession: sceneSession))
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
    @State private var sessionHolder = LazySceneSessionHolder()
    @ViewBuilder let content: () -> Content

    var body: some View {
        let sceneSession = sessionHolder.resolve(environment: environment, isMainWindow: false)
        content()
            .environment(environment)
            .environment(sceneSession)
            .modifier(AuxiliaryScenePhaseSideEffectModifier(sceneSession: sceneSession))
            .onDisappear {
                sceneSession.disconnect()
            }
    }
}

#if DEBUG
private let debugSceneRebuildLaunchArgument = "--debug-rebuild-scene-after-background"

/// `resume-count` counts resyncs (one per background trip, #109; asserted in
/// `AppResumeControllerTests`) and `resume-phase` lets UI tests wait for a resync to finish.
/// `scene-count` is how many distinct scenes this process has built, so a test can prove a
/// discarded scene really came back as a new one.
private struct ResumeCountProbe: View {
    @MainActor private static var scenesSeen: Set<UUID> = []
    let controller: AppResumeController
    let scene: UUID

    var body: some View {
        let args = ProcessInfo.processInfo.arguments
        if args.contains("--demo-live-resume") || args.contains(debugSceneRebuildLaunchArgument) {
            let _ = Self.scenesSeen.insert(scene)
            Color.clear.frame(width: 1, height: 1)
                .accessibilityElement()
                .accessibilityIdentifier("resume-count")
                .accessibilityValue("\(controller.resyncCount)")
                .allowsHitTesting(false)
            Color.clear.frame(width: 1, height: 1)
                .accessibilityElement()
                .accessibilityIdentifier("resume-phase")
                .accessibilityValue(controller.phase.rawValue)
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
    @Environment(\.hcScenePhase) private var phase
    @ViewBuilder let content: () -> Content
    @State private var generation = 0
    @State private var wasBackgrounded = false

    var body: some View {
        content()
            .id(generation)
            .onChange(of: phase) { _, newPhase in
                guard ProcessInfo.processInfo.arguments.contains(debugSceneRebuildLaunchArgument) else { return }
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
