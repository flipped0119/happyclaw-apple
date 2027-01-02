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
    /// Inline sidebar collapse action injected into `SidebarMinimalHeaderRow` by the floating
    /// overlay drawer so the `sidebar.leading` button aligns on the same header row without a blank nav bar.
    @Entry var hcSidebarCollapseAction: HCSidebarCollapseAction? = nil
    /// Native `.topBarLeading` sidebar expand action injected into `ChatFeatureView` on regular windows
    /// without a vertical system toolbar (unfolded Duo portrait & iPad) so `sidebar.leading` sits on the
    /// exact navigation bar midline beside `ChatTitleCapsule` (FLP-533).
    @Entry var hcCollapsedSidebarExpandAction: HCSidebarCollapseAction? = nil
}

struct HCSidebarCollapseAction: Sendable {
    let perform: @MainActor @Sendable () -> Void
}

/// Pure policy ensuring compact shells always retain a sidebar modal host even when `hcSidebarTransientState` is shared.
enum HCSidebarModalsHostPolicy: Equatable, Sendable {
    static func shouldMountLocalModalsHost(modalsHoistedByShell: Bool) -> Bool {
        !modalsHoistedByShell
    }
}

/// Lifted transient UI state for `SessionsListContentView` so folding between flat `UISplitViewController`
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
    var showWorkspaceScopeManager = false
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
    /// flexing while typing from disrupting active text entry or Pinyin composition.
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

/// Presentation-layer spring glide for foldable posture pane transitions (Alma `DuoHome.glide` pattern).
///
/// Animates `CALayer.transform` strictly on the presentation layer so each pane view's own `bounds`
/// and `transform` stay identity across rapid multi-pass foldable display transitions.
@MainActor
enum HCDuoBookGlideAnimator {
    static let springMass: CGFloat = 1.0
    static let springStiffness: CGFloat = 280
    static let springDamping: CGFloat = 33.5
    static let animationKey = "hcDuoBookPaneGlide"

    /// Applies presentation-layer spring glide animations to all panes whose frame shifted cleanly
    /// between containers. Returns the number of live panes animated.
    @discardableResult
    static func glide(
        _ previousFrames: [(UIView, CGRect)],
        in container: UIView,
        reduceMotionEnabled: Bool = UIAccessibility.isReduceMotionEnabled
    ) -> Int {
        guard !previousFrames.isEmpty, !reduceMotionEnabled else { return 0 }
        var animatedCount = 0
        for (pane, previous) in previousFrames {
            guard pane.window != nil else { continue }
            let target = pane.convert(pane.bounds, to: container)
            guard let delta = HCDuoHomeLayoutPolicy.glideTransformDelta(from: previous, to: target) else {
                continue
            }

            let from = CGAffineTransform(translationX: delta.dx, y: delta.dy)
                .scaledBy(x: delta.scaleX, y: delta.scaleY)
            let spring = CASpringAnimation(keyPath: "transform")
            spring.fromValue = CATransform3DMakeAffineTransform(from)
            spring.toValue = CATransform3DIdentity
            spring.mass = springMass
            spring.stiffness = springStiffness
            spring.damping = springDamping
            spring.initialVelocity = 0
            spring.duration = spring.settlingDuration
            pane.layer.add(spring, forKey: animationKey)
            animatedCount += 1
        }
        return animatedCount
    }
}

/// Book Posture container wrapper around iOS 27.1+ `UIArrangementViewController(.split)`
/// and direct root-view `UIHingeInteraction` attachment (Alma `DuoFoldHost` pattern).
@MainActor
final class HCDuoFoldHost {
    let controller: UIViewController
    private let place: @MainActor (UIViewController?, UIViewController?) -> Void

    init(
        controller: UIViewController,
        place: @escaping @MainActor (UIViewController?, UIViewController?) -> Void
    ) {
        self.controller = controller
        self.place = place
    }

    static func make(onLayout: @escaping @MainActor () -> Void) -> HCDuoFoldHost? {
        #if compiler(>=6.4)
        guard #available(iOS 27.1, *) else { return nil }
        let arrangement = HCDuoArrangementController()
        arrangement.onLayout = onLayout
        arrangement.updateArrangement(.split)
        return HCDuoFoldHost(controller: arrangement) { leading, trailing in
            arrangement.setViewController(leading, for: .primary)
            arrangement.setViewController(trailing, for: .secondary)
        }
        #else
        return nil
        #endif
    }

    /// Attaches iOS 27.1+ `UIHingeInteraction` directly onto the full-bounds root container `UIView`
    /// (replacing the legacy 0×0 background probe) and reports every physical hinge status/angle update.
    static func installHingeInteraction(
        on view: UIView,
        onUpdate: @escaping @MainActor (HCDuoHingeState) -> Void
    ) {
        #if compiler(>=6.4)
        guard #available(iOS 27.1, *) else { return }
        let interaction = UIHingeInteraction { _, update in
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
            onUpdate(mapped)
        }
        view.addInteraction(interaction)
        #else
        _ = (view, onUpdate)
        #endif
    }

    func show(leading: UIViewController?, trailing: UIViewController?) {
        place(leading, trailing)
    }
}

#if compiler(>=6.4)
@available(iOS 27.1, *)
@MainActor
final class HCDuoArrangementController: UIArrangementViewController {
    var onLayout: (@MainActor () -> Void)?

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        onLayout?()
    }
}
#endif

/// SwiftUI bridge hosting the single persistent UIKit foldable home container (`HCDuoHomeController`)
/// across all regular-width UIKit windows (iPhone Duo tall / wide / Book Posture, iPad, iPad on Mac).
///
/// Never declares `@Environment(AppStore.self)` (takes `store` and `scene` explicitly from the owning
/// shell so `env_appstore_views` never grows).
struct HCDuoHomeHost<Primary: View, Secondary: View>: UIViewControllerRepresentable {
    let store: AppStore
    let scene: SceneSession
    let primary: Primary
    let secondary: Secondary
    let configuration: HCDuoHomeController.Configuration
    let modalProbe: HCDuoWindowModalProbeBox
    let onHingeStateChange: @MainActor (HCDuoHingeState) -> Void
    let onSidebarCollapsedChange: @MainActor (Bool) -> Void
    let onDrawerInteractiveRevealChange: @MainActor (Bool) -> Void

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

    func makeUIViewController(context: Context) -> HCDuoHomeController {
        let controller = HCDuoHomeController(
            primary: hosted(primary),
            secondary: hosted(secondary),
            configuration: configuration
        )
        controller.modalProbe = modalProbe
        controller.onHingeStateChange = onHingeStateChange
        controller.onSidebarCollapsedChange = onSidebarCollapsedChange
        controller.onDrawerInteractiveRevealChange = onDrawerInteractiveRevealChange
        controller.applyPaletteBackgrounds(
            sidebar: UIColor(palette.groupedBackground),
            detail: UIColor(palette.canvas),
            isDark: palette.isDark,
            reduceGlassEffects: palette.reduceGlassEffects
        )
        return controller
    }

    func updateUIViewController(_ controller: HCDuoHomeController, context: Context) {
        controller.modalProbe = modalProbe
        controller.onHingeStateChange = onHingeStateChange
        controller.onSidebarCollapsedChange = onSidebarCollapsedChange
        controller.onDrawerInteractiveRevealChange = onDrawerInteractiveRevealChange
        controller.updateContent(
            primary: hosted(primary),
            secondary: hosted(secondary)
        )
        controller.applyPaletteBackgrounds(
            sidebar: UIColor(palette.groupedBackground),
            detail: UIColor(palette.canvas),
            isDark: palette.isDark,
            reduceGlassEffects: palette.reduceGlassEffects
        )
        controller.applyConfiguration(configuration)
    }
}

#endif
