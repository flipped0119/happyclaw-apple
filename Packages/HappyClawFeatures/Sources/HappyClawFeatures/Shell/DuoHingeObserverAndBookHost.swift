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
    /// owned by `SceneSession` so switching into/out of Duo Book Posture preserves edits and shares search state.
    @Entry var hcSidebarTransientState: HCSidebarTransientState? = nil
    /// True only when an enclosing regular shell (`UnifiedRegularSplitShell`) mounts a hoisted
    /// `SessionsListModalsHost`; compact shells leave this `false` so `SessionsListContentView` mounts its own host.
    @Entry var hcSidebarModalsHoisted = false
}

/// Pure policy ensuring compact shells always retain a sidebar modal host even when `hcSidebarTransientState` is shared.
enum HCSidebarModalsHostPolicy: Equatable, Sendable {
    static func shouldMountLocalModalsHost(modalsHoistedByShell: Bool) -> Bool {
        !modalsHoistedByShell
    }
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
    var inChatSearchFocusTrigger: Int = 0

    var hasActiveModal: Bool {
        workspacePendingDelete != nil
            || workspacePendingRename != nil
            || workspaceForFiles != nil
            || settingsWorkspace != nil
            || workspaceForIconPicker != nil
            || sessionPendingDelete != nil
            || sessionProtectedFromDelete != nil
            || sessionPendingCreateGroup != nil
            || sessionPendingRename != nil
    }

    func reset() {
        workspacePendingDelete = nil
        workspacePendingRename = nil
        workspaceRenameDraft = ""
        workspaceForFiles = nil
        settingsWorkspace = nil
        directoryFilterMode = .all
        workItemGroupExpandedByWorkspace = [:]
        workItemGroupLimitByWorkspace = [:]
        directoryFilterBarManualOpen = false
        archivedSectionExpanded = false
        workspaceForIconPicker = nil
        sessionPendingDelete = nil
        sessionProtectedFromDelete = nil
        sessionPendingCreateGroup = nil
        newCustomGroupNameDraft = ""
        sessionPendingRename = nil
        sessionRenameDraft = ""
        agentsSearchText = ""
        automationsSearchText = ""
        queuedFollowUpsCollapsed = false
        queuedFollowUpsExpandedIds = []
        queuedFollowUpEditingId = nil
        queuedFollowUpEditingDraft = ""
        queuedFollowUpEditingSessionKey = nil
        inChatSearchVisible = false
        inChatSearchQuery = ""
        inChatSearchMatchIndex = 0
        inChatSearchFocusTrigger = 0
    }
}

/// Lightweight transition-protection probe box bound to the shell window so Book Posture transitions
/// defer while any descendant modal sheet/editor, active voice recording/transcription, or focused
/// text input / IME composition is running, reconciling against the latest desired posture without
/// capturing stale view struct copies (FLP-495).
@MainActor
final class HCDuoWindowModalProbeBox {
    var latestDesiredBookPosture = false
    var isVoiceDictationActive = false
    /// Test-only hook allowing unit tests to inject modal presentation state deterministically.
    var modalPresentationOverride: (() -> Bool)?
    /// Test-only hook allowing unit tests to inject active text-input / IME composition state deterministically.
    var textInputActiveOverride: (() -> Bool)?

    #if canImport(UIKit)
    weak var window: UIWindow? {
        didSet {
            onWindowChanged?(window)
        }
    }
    var onWindowChanged: ((UIWindow?) -> Void)?

    var hasActiveModalPresentation: Bool {
        if let modalPresentationOverride { return modalPresentationOverride() }
        return window?.rootViewController?.presentedViewController != nil
    }

    /// True when any view inside this scene's window currently holds text-input first responder
    /// focus or has active IME marked text (`markedTextRange != nil`), preventing slight hinge
    /// flexing while typing from tearing down `ChatFeatureView` and losing Pinyin composition.
    /// Scoped strictly to `self.window` so typing in a sibling window never blocks this window.
    var hasActiveTextInputOrIME: Bool {
        if let textInputActiveOverride { return textInputActiveOverride() }
        guard let window else { return false }
        return Self.containsActiveTextInputOrIME(in: window)
    }

    static func containsActiveTextInputOrIME(in root: UIView) -> Bool {
        var stack: [UIView] = [root]
        while let current = stack.popLast() {
            if current.isFirstResponder {
                if current is UITextInput || current is UITextView || current is UITextField {
                    return true
                }
            } else if let textInput = current as? UITextInput, textInput.markedTextRange != nil {
                return true
            }
            if !current.subviews.isEmpty {
                stack.append(contentsOf: current.subviews)
            }
        }
        return false
    }
    #else
    var hasActiveModalPresentation: Bool {
        if let modalPresentationOverride { return modalPresentationOverride() }
        return false
    }

    var hasActiveTextInputOrIME: Bool {
        if let textInputActiveOverride { return textInputActiveOverride() }
        return false
    }
    #endif

    var shouldDeferPostureSwap: Bool {
        hasActiveModalPresentation || isVoiceDictationActive || hasActiveTextInputOrIME
    }

    func resolvedNextPosture(currentBookPosture: Bool) -> Bool {
        // Short-circuit before running the window-wide UIKit responder/IME probe when no posture
        // change is pending so steady hinge samples perform zero main-thread view-tree traversal.
        guard latestDesiredBookPosture != currentBookPosture else {
            return currentBookPosture
        }
        return HCDuoFoldPosturePolicy.resolvedBookPosture(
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
            guard HCDuoFoldPosturePolicy.shouldReportHingeChange(from: lastReported, to: state) else { return }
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
    var creaseInsets: HCDuoCreaseInsets = .zero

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
    @Environment(\.hcSidebarModalsHoisted) private var sidebarModalsHoisted
    @Environment(\.chatRowUIState) private var chatRowUIState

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
            .environment(\.hcSidebarModalsHoisted, sidebarModalsHoisted)
            .environment(\.chatRowUIState, chatRowUIState)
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
        controller.applyCreaseInsets(creaseInsets)
        controller.applyPaletteBackgrounds(
            sidebar: UIColor(palette.groupedBackground),
            detail: UIColor(palette.canvas)
        )
        return controller
    }

    func updateUIViewController(_ controller: HCDuoBookArrangementController, context: Context) {
        controller.updateContent(primary: hosted(primary), secondary: hosted(secondary))
        controller.applyCreaseInsets(creaseInsets)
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
    private var pendingCreaseInsets: HCDuoCreaseInsets = .zero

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
        applyCreaseInsets(pendingCreaseInsets)
    }

    func updateContent(primary: AnyView, secondary: AnyView) {
        primaryHost.rootView = primary
        secondaryHost.rootView = secondary
    }

    /// Applies Book Posture physical-hinge safe insets via `additionalSafeAreaInsets` so
    /// navigation bars remain full-bleed across each pane while safe-area content clears the crease.
    func applyCreaseInsets(_ crease: HCDuoCreaseInsets) {
        pendingCreaseInsets = crease
        let isRTL = viewIfLoaded?.effectiveUserInterfaceLayoutDirection == .rightToLeft
        let primaryInsets = isRTL
            ? UIEdgeInsets(top: 0, left: crease.primaryTrailing, bottom: 0, right: 0)
            : UIEdgeInsets(top: 0, left: 0, bottom: 0, right: crease.primaryTrailing)
        let secondaryInsets = isRTL
            ? UIEdgeInsets(top: 0, left: 0, bottom: 0, right: crease.secondaryLeading)
            : UIEdgeInsets(top: 0, left: crease.secondaryLeading, bottom: 0, right: 0)
        if primaryHost.additionalSafeAreaInsets != primaryInsets {
            primaryHost.additionalSafeAreaInsets = primaryInsets
        }
        if secondaryHost.additionalSafeAreaInsets != secondaryInsets {
            secondaryHost.additionalSafeAreaInsets = secondaryInsets
        }
    }

    func applyPaletteBackgrounds(sidebar: UIColor, detail: UIColor) {
        view.backgroundColor = detail
        primaryHost.view.backgroundColor = sidebar
        secondaryHost.view.backgroundColor = detail
    }

    override func viewDidLayoutSubviews() {
        applyCreaseInsets(pendingCreaseInsets)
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
