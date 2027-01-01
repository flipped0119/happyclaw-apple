import SwiftUI
import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit
#if canImport(UIKit)
import QuartzCore
import UIKit
#endif

extension EnvironmentValues {
    /// Live hinge status & opening angle (radians) reported by iOS 27.1+ `UIHingeInteraction`.
    @Entry var hcDuoHingeState: HCDuoHingeState = .unavailable
    /// Lifted sidebar transient UI state (rename drafts, filters, expanded work-item groups, sheets)
    /// owned by `UnifiedRegularSplitShell` so switching into/out of Duo Book Posture preserves edits.
    @Entry var hcSidebarTransientState: HCSidebarTransientState? = nil
}

/// Lifted transient UI state for `SessionsListContentView` so folding between flat `NavigationSplitView`
/// and Duo Book Posture (`UIArrangementViewController`) never discards in-progress rename drafts,
/// workspace directory filters, or disclosure states.
@MainActor
@Observable
final class HCSidebarTransientState {
    var workspacePendingDelete: WorkspaceGroup?
    var workspacePendingRename: WorkspaceGroup?
    var workspaceRenameDraft = ""
    var workspaceForFiles: WorkspaceGroup?
    var settingsWorkspace: WorkspaceGroup?
    var directoryFilterMode: HCWorkspaceSidebarFilterMode = .all
    var workItemGroupExpandedByWorkspace: [String: Bool] = [:]
    var workItemGroupLimitByWorkspace: [String: Int] = [:]
    var directoryFilterBarManualOpen = false
    var archivedSectionExpanded = false
    var workspaceForIconPicker: WorkspaceGroup?
    var sessionPendingDelete: (workspaceJid: String, session: SessionInfo)?
    var sessionProtectedFromDelete: (workspaceJid: String, session: SessionInfo, groupName: String)?
    var sessionPendingCreateGroup: (workspaceJid: String, session: SessionInfo)?
    var newCustomGroupNameDraft = ""
    var sessionPendingRename: (workspaceJid: String, session: SessionInfo)?
    var sessionRenameDraft = ""
    var agentsSearchText = ""
    var automationsSearchText = ""
    var queuedFollowUpsCollapsed = false
    var queuedFollowUpsExpandedIds: Set<String> = []
    var queuedFollowUpEditingId: String?
    var queuedFollowUpEditingDraft = ""
    var queuedFollowUpEditingSessionKey: String?
    var inChatSearchVisible = false
    var inChatSearchQuery = ""
    var inChatSearchMatchIndex = 0
}

/// Lightweight transition-protection probe box bound to the shell window so Book Posture transitions
/// defer while any descendant modal sheet/editor OR active voice recording/transcription is running,
/// reconciling against the latest desired posture without capturing stale view struct copies.
@MainActor
final class HCDuoWindowModalProbeBox {
    var latestDesiredBookPosture = false
    var isVoiceDictationActive = false
    /// Test-only hook allowing unit tests to inject modal presentation state deterministically.
    var modalPresentationOverride: (() -> Bool)?

    #if canImport(UIKit)
    weak var window: UIWindow?

    var hasActiveModalPresentation: Bool {
        if let modalPresentationOverride { return modalPresentationOverride() }
        return window?.rootViewController?.presentedViewController != nil
    }
    #else
    var hasActiveModalPresentation: Bool {
        if let modalPresentationOverride { return modalPresentationOverride() }
        return false
    }
    #endif

    var shouldDeferPostureSwap: Bool {
        hasActiveModalPresentation || isVoiceDictationActive
    }

    func resolvedNextPosture(currentBookPosture: Bool) -> Bool {
        HCDuoFoldPosturePolicy.resolvedBookPosture(
            wantsBookPosture: latestDesiredBookPosture,
            currentBookPosture: currentBookPosture,
            hasActiveModalPresentation: shouldDeferPostureSwap
        )
    }
}

#if canImport(UIKit)

/// Zero-size UIKit probe mounting the public iOS 27.1+ `UIHingeInteraction` to observe real-time
/// foldable hinge status and angle (radians) without interfering with hit-testing or layout.
struct HCDuoHingeObserverView: UIViewRepresentable {
    let modalProbe: HCDuoWindowModalProbeBox
    let onChange: @MainActor (HCDuoHingeState) -> Void

    func makeUIView(context: Context) -> HingeProbeView {
        let probe = HingeProbeView()
        probe.modalProbe = modalProbe
        probe.onChange = onChange
        return probe
    }

    func updateUIView(_ uiView: HingeProbeView, context: Context) {
        uiView.modalProbe = modalProbe
        uiView.onChange = onChange
        modalProbe.window = uiView.window
    }

    final class HingeProbeView: UIView {
        weak var modalProbe: HCDuoWindowModalProbeBox?
        var onChange: @MainActor (HCDuoHingeState) -> Void = { _ in }
        private var lastReported: HCDuoHingeState?
        private var didInstallInteraction = false

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = true
            backgroundColor = .clear
            isAccessibilityElement = false
        }

        required init?(coder: NSCoder) {
            nil
        }

        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            nil
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            modalProbe?.window = window
            if window != nil {
                installHingeInteractionIfSupported()
            }
        }

        func installHingeInteractionIfSupported() {
            guard !didInstallInteraction else { return }
            didInstallInteraction = true
            #if compiler(>=6.4)
            guard #available(iOS 27.1, *) else { return }
            let interaction = UIHingeInteraction { [weak self] _, update in
                guard let self else { return }
                let mapped: HCDuoHingeState
                if let hinge = update.hinge {
                    let status: HCDuoHingeStatus = switch hinge.status {
                    case .unknown: .unknown
                    case .closed: .closed
                    case .partiallyOpen: .partiallyOpen
                    case .fullyOpen: .fullyOpen
                    @unknown default: .unknown
                    }
                    mapped = HCDuoHingeState(status: status, angleRadians: Double(hinge.angle))
                } else {
                    mapped = .unavailable
                }
                self.report(mapped)
            }
            addInteraction(interaction)
            #endif
        }

        private func report(_ state: HCDuoHingeState) {
            guard state != lastReported else { return }
            lastReported = state
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.onChange(state)
            }
        }
    }
}

/// Presentation-layer spring glide for foldable posture pane transitions (Alma pattern).
///
/// Animates `CALayer.transform` strictly on the presentation layer so the view's own `bounds`
/// and `transform` stay untouched across rapid multi-pass foldable display transitions.
@MainActor
enum HCDuoBookGlideAnimator {
    static let springMass: CGFloat = 1.0
    static let springStiffness: CGFloat = 280
    static let springDamping: CGFloat = 33.5
    private static let animationKey = "hcDuoBookPaneGlide"

    static func glide(_ previousFrames: [(UIView, CGRect)], in container: UIView) {
        guard !previousFrames.isEmpty, !UIAccessibility.isReduceMotionEnabled else { return }
        for (pane, previous) in previousFrames {
            guard pane.window != nil else { continue }
            let target = pane.convert(pane.bounds, to: container)
            guard target.width > 0, target.height > 0 else { continue }
            let deltaX = previous.midX - target.midX
            let deltaY = previous.midY - target.midY
            let scaleX = previous.width / target.width
            let scaleY = previous.height / target.height
            let hasMeaningfulDelta = abs(deltaX) > 0.5
                || abs(deltaY) > 0.5
                || abs(scaleX - 1) > 0.005
                || abs(scaleY - 1) > 0.005
            guard hasMeaningfulDelta else { continue }

            let from = CGAffineTransform(translationX: deltaX, y: deltaY)
                .scaledBy(x: scaleX, y: scaleY)
            let spring = CASpringAnimation(keyPath: "transform")
            spring.fromValue = CATransform3DMakeAffineTransform(from)
            spring.toValue = CATransform3DIdentity
            spring.mass = springMass
            spring.stiffness = springStiffness
            spring.damping = springDamping
            spring.initialVelocity = 0
            spring.duration = spring.settlingDuration
            pane.layer.add(spring, forKey: animationKey)
        }
    }
}

#if compiler(>=6.4)
/// Book Posture container backed by iOS 27.1+ public `UIArrangementViewController` (`updateArrangement(.split)`),
/// splitting the primary sidebar and secondary detail cleanly along the physical Duo hinge crease with
/// presentation-layer `CASpringAnimation` pane glide.
@available(iOS 27.1, *)
struct HCDuoBookArrangementHost<Primary: View, Secondary: View>: UIViewControllerRepresentable {
    let primary: Primary
    let secondary: Secondary

    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @Environment(AppEnvironment.self) private var appEnvironment: AppEnvironment?
    @Environment(\.chatUIHost) private var chatUIHost
    @Environment(\.hcPalette) private var palette
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.hcScenePhase) private var scenePhase
    @Environment(\.hcToolbarVerticalEdge) private var toolbarVerticalEdge
    @Environment(\.hcDuoHingeState) private var duoHingeState
    @Environment(\.hcSidebarTransientState) private var sidebarTransientState

    private func hosted<V: View>(_ content: V) -> AnyView {
        let base = content
            .environment(store)
            .environment(scene)
            .environment(\.chatUIHost, chatUIHost)
            .environment(\.hcPalette, palette)
            .environment(\.colorScheme, colorScheme)
            .environment(\.hcScenePhase, scenePhase)
            .environment(\.hcToolbarVerticalEdge, toolbarVerticalEdge)
            .environment(\.hcDuoHingeState, duoHingeState)
            .environment(\.hcSidebarTransientState, sidebarTransientState)
            .tint(palette.accent)
        if let appEnvironment {
            return AnyView(base.environment(appEnvironment))
        }
        return AnyView(base)
    }

    func makeUIViewController(context: Context) -> HCDuoBookArrangementController {
        let controller = HCDuoBookArrangementController(
            primary: hosted(primary),
            secondary: hosted(secondary)
        )
        controller.applyPaletteBackgrounds(
            sidebar: UIColor(palette.groupedBackground),
            detail: UIColor(palette.canvas)
        )
        return controller
    }

    func updateUIViewController(_ controller: HCDuoBookArrangementController, context: Context) {
        controller.updateContent(primary: hosted(primary), secondary: hosted(secondary))
        controller.applyPaletteBackgrounds(
            sidebar: UIColor(palette.groupedBackground),
            detail: UIColor(palette.canvas)
        )
    }
}

@available(iOS 27.1, *)
@MainActor
final class HCDuoBookArrangementController: UIArrangementViewController {
    private let primaryHost: UIHostingController<AnyView>
    private let secondaryHost: UIHostingController<AnyView>
    private var lastPrimaryFrame: CGRect?
    private var lastSecondaryFrame: CGRect?

    init(primary: AnyView, secondary: AnyView) {
        self.primaryHost = UIHostingController(rootView: primary)
        self.secondaryHost = UIHostingController(rootView: secondary)
        super.init()
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        primaryHost.view.clipsToBounds = true
        secondaryHost.view.clipsToBounds = true
        updateArrangement(.split)
        setViewController(primaryHost, for: .primary)
        setViewController(secondaryHost, for: .secondary)
    }

    func updateContent(primary: AnyView, secondary: AnyView) {
        primaryHost.rootView = primary
        secondaryHost.rootView = secondary
    }

    func applyPaletteBackgrounds(sidebar: UIColor, detail: UIColor) {
        view.backgroundColor = detail
        primaryHost.view.backgroundColor = sidebar
        secondaryHost.view.backgroundColor = detail
    }

    override func viewDidLayoutSubviews() {
        let previousFrames = capturedPreviousFrames()
        super.viewDidLayoutSubviews()
        if !previousFrames.isEmpty {
            HCDuoBookGlideAnimator.glide(previousFrames, in: view)
        }
        recordCurrentFrames()
    }

    private func capturedPreviousFrames() -> [(UIView, CGRect)] {
        guard view.window != nil, !UIAccessibility.isReduceMotionEnabled else { return [] }
        var frames: [(UIView, CGRect)] = []
        if let lastPrimaryFrame, primaryHost.view.window != nil, !primaryHost.view.isHidden {
            frames.append((primaryHost.view, lastPrimaryFrame))
        }
        if let lastSecondaryFrame, secondaryHost.view.window != nil, !secondaryHost.view.isHidden {
            frames.append((secondaryHost.view, lastSecondaryFrame))
        }
        return frames
    }

    private func recordCurrentFrames() {
        guard view.window != nil else { return }
        if primaryHost.view.window != nil {
            let frame = primaryHost.view.convert(primaryHost.view.bounds, to: view)
            if frame.width > 0, frame.height > 0 {
                lastPrimaryFrame = frame
            }
        }
        if secondaryHost.view.window != nil {
            let frame = secondaryHost.view.convert(secondaryHost.view.bounds, to: view)
            if frame.width > 0, frame.height > 0 {
                lastSecondaryFrame = frame
            }
        }
    }
}
#endif

#else

/// macOS fallback: no physical hinge sensor.
struct HCDuoHingeObserverView: View {
    let modalProbe: HCDuoWindowModalProbeBox
    let onChange: @MainActor (HCDuoHingeState) -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

#endif
