import SwiftUI
import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

#if canImport(UIKit)
import QuartzCore
import UIKit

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
        controller.applyPaletteBackgrounds(
            sidebar: UIColor(palette.groupedBackground),
            detail: UIColor(palette.canvas),
            isDark: palette.isDark
        )
        return controller
    }

    func updateUIViewController(_ controller: HCDuoHomeController, context: Context) {
        controller.modalProbe = modalProbe
        controller.onHingeStateChange = onHingeStateChange
        controller.onSidebarCollapsedChange = onSidebarCollapsedChange
        controller.updateContent(
            primary: hosted(primary),
            secondary: hosted(secondary)
        )
        controller.applyPaletteBackgrounds(
            sidebar: UIColor(palette.groupedBackground),
            detail: UIColor(palette.canvas),
            isDark: palette.isDark
        )
        controller.applyConfiguration(configuration)
    }
}

/// Persistent UIKit foldable root container (aligned with Alma's `DuoHomeController`) with **zero
/// `UISplitViewController`** to mathematically eliminate iOS 27.3.1 `_UISplitViewControllerAdaptiveImpl._solveLayout`
/// 4 GB allocation loops while delivering a full-width non-compressing chat canvas and floating Liquid Glass
/// overlay sidebar drawer.
///
/// Key invariants:
/// - **Zero `UISplitViewController`**: never allocates or mounts `UISplitViewController` anywhere in its hierarchy.
/// - **Full-width non-compressing detail canvas**: in flat `wide` / `tall` postures, `secondaryNav.view.frame`
///   always equals `view.bounds` (100% width), never reflowing chat messages or jumping scroll offsets when
///   opening or closing the sidebar.
/// - **Floating Liquid Glass overlay drawer**: `primaryNav` slides over `secondaryNav` inside a rounded
///   floating Liquid Glass card with a tappable dim scrim and 120 Hz transform-only interactive drag gestures
///   (leading-edge swipe to open, scrim/non-row swipe to close).
/// - **Lossless Book Posture migration**: `primaryHost` and `secondaryHost` are allocated once and migrated
///   intact into iOS 27.1+ `UIArrangementViewController(.split)` along the physical hinge crease, gliding
///   smoothly from live `visiblePaneFrames()` via presentation-layer `CASpringAnimation` (`mass=1.0, stiffness=280, damping=33.5`).
/// - **Direct root-view hinge observation**: installs `UIHingeInteraction` directly on `self.view` with
///   `0.035 rad` micro-jitter deadzone filtering.
@MainActor
final class HCDuoHomeController: UIViewController {
    struct Configuration: Equatable, Sendable {
        var isBookPosture: Bool = false
        var isSidebarCollapsed: Bool = false
        var preferredPrimaryColumnWidth: CGFloat = HCDuoHomeLayoutPolicy.defaultPreferredColumnWidth
        var minPrimaryColumnWidth: CGFloat = HCDuoHomeLayoutPolicy.defaultMinColumnWidth
        var maxPrimaryColumnWidth: CGFloat = HCDuoHomeLayoutPolicy.defaultMaxColumnWidth
        var creaseInsets: HCDuoCreaseInsets = .zero
        /// Optional test override bypassing `traitCollection.horizontalSizeClass` in headless unit tests.
        var isRegularWidthOverride: Bool? = nil
    }

    let primaryHost: UIHostingController<AnyView>
    let secondaryHost: UIHostingController<AnyView>
    let primaryNav = UINavigationController()
    let secondaryNav = UINavigationController()

    /// Interactive floating overlay chrome (active in flat `wide` / `tall` modes; hidden in Book Posture).
    let scrimView = UIView()
    let drawerShadowView = UIView()
    let drawerChromeView = UIView()
    let drawerGlassView = UIVisualEffectView(effect: nil)
    private let drawerTintView = UIView()

    var openEdgePan: UIPanGestureRecognizer?
    var closeDrawerPan: UIPanGestureRecognizer?
    var scrimTap: UITapGestureRecognizer?

    weak var modalProbe: HCDuoWindowModalProbeBox? {
        didSet {
            if isViewLoaded {
                modalProbe?.window = view.window
            }
        }
    }
    var onHingeStateChange: (@MainActor (HCDuoHingeState) -> Void)?
    var onSidebarCollapsedChange: (@MainActor (Bool) -> Void)?

    /// Test-injectable accessibility hooks.
    var isReduceMotionEnabled: @MainActor () -> Bool = { UIAccessibility.isReduceMotionEnabled }
    var isReduceTransparencyEnabled: @MainActor () -> Bool = { UIAccessibility.isReduceTransparencyEnabled }

    private let foldHostFactory: @MainActor (@escaping @MainActor () -> Void) -> HCDuoFoldHost?
    private let installsSystemHingeInteraction: Bool
    private lazy var foldHost: HCDuoFoldHost? = foldHostFactory { [weak self] in
        self?.view.setNeedsLayout()
    }

    private(set) var configuration: Configuration
    private(set) var activeMode: HCDuoHomeMode = .wide
    private(set) var isUsingBookArrangement = false
    private(set) var lastVisiblePaneFrameCount = 0
    private(set) var lastGlideAnimatedPaneCount = 0
    private(set) var totalGlideTriggerCount = 0

    private var foldPlaced = false
    private var isUpdatingLayout = false
    var isDrawerVisuallyOpen = false
    var activeDrawerDragOpening: Bool?
    var activeDrawerDragProgress: CGFloat = 0
    private var drawerAnimationGeneration: UInt64 = 0
    private var lastAppliedLayoutKey = ""
    private var lastReportedHingeState: HCDuoHingeState?
    private var lastAppliedSidebarColor: UIColor?
    private var lastAppliedDetailColor: UIColor?
    private var lastAppliedIsDark: Bool?
    private var lastAppliedReduceTransparency: Bool?
    private var lastAppliedGlassInBookMode: Bool?
    private var pendingSidebarColor: UIColor = .secondarySystemGroupedBackground
    private var pendingDetailColor: UIColor = .systemBackground
    private var pendingIsDark = false

    init(
        primary: AnyView,
        secondary: AnyView,
        configuration: Configuration = Configuration(),
        installsSystemHingeInteraction: Bool = true,
        foldHostFactory: @escaping @MainActor (@escaping @MainActor () -> Void) -> HCDuoFoldHost? = { onLayout in
            HCDuoFoldHost.make(onLayout: onLayout)
        }
    ) {
        self.primaryHost = UIHostingController(rootView: primary)
        self.secondaryHost = UIHostingController(rootView: secondary)
        self.configuration = configuration
        self.installsSystemHingeInteraction = installsSystemHingeInteraction
        self.foldHostFactory = foldHostFactory
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        primaryHost.view.clipsToBounds = true
        secondaryHost.view.clipsToBounds = true

        primaryNav.setViewControllers([primaryHost], animated: false)
        secondaryNav.setViewControllers([secondaryHost], animated: false)
        primaryNav.setNavigationBarHidden(true, animated: false)
        secondaryNav.setNavigationBarHidden(true, animated: false)

        configureDrawerChrome()
        installDrawerGestures()

        let initialMode = resolvedMode(for: view.bounds.size)
        activeMode = initialMode
        if initialMode == .book, let foldHost {
            isUsingBookArrangement = true
            scrimView.isHidden = true
            drawerShadowView.isHidden = true
            adopt(foldHost.controller, in: view, at: 0)
            placeFoldPanes()
            applyCreaseInsets(configuration.creaseInsets)
        } else {
            adopt(secondaryNav, in: view, at: 0)
            adopt(primaryNav, in: drawerGlassView.contentView)
            applyCreaseInsets(.zero)
            isDrawerVisuallyOpen = !configuration.isSidebarCollapsed && initialMode != .compact
            layoutOverlayDrawerChrome()
            applyDrawerVisualState(open: isDrawerVisuallyOpen, animated: false)
        }

        applyPaletteBackgrounds(
            sidebar: pendingSidebarColor,
            detail: pendingDetailColor,
            isDark: pendingIsDark
        )

        if installsSystemHingeInteraction {
            HCDuoFoldHost.installHingeInteraction(on: view) { [weak self] state in
                self?.receiveHingeState(state)
            }
        }
    }

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        modalProbe?.window = viewIfLoaded?.window
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        modalProbe?.window = view.window
        invalidateLayout()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        modalProbe?.window = view.window

        if view.window != nil {
            primaryNav.traitOverrides.horizontalSizeClass = traitCollection.horizontalSizeClass
            secondaryNav.traitOverrides.horizontalSizeClass = traitCollection.horizontalSizeClass
        }

        if isUsingBookArrangement {
            if let bookView = foldHost?.controller.view, bookView.frame != view.bounds {
                bookView.frame = view.bounds
            }
        } else {
            if secondaryNav.view.frame != view.bounds {
                secondaryNav.view.frame = view.bounds
            }
            layoutOverlayDrawerChrome()
        }

        applyDrawerMaterialIfNeeded()
        layoutColumns()
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        if isViewLoaded, !isUsingBookArrangement {
            layoutOverlayDrawerChrome()
        }
    }

    override func viewWillTransition(
        to size: CGSize,
        with coordinator: any UIViewControllerTransitionCoordinator
    ) {
        if activeDrawerDragOpening != nil {
            cancelActiveDrawerDrag()
        }
        let didConvergeNarrow = convergeForNarrowTransitionIfNeeded(targetSize: size)
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: { [weak self] _ in
            guard let self, self.isViewLoaded, !self.isUsingBookArrangement else { return }
            self.secondaryNav.view.frame = self.view.bounds
            self.layoutOverlayDrawerChrome()
        }, completion: { [weak self] _ in
            guard let self else { return }
            if didConvergeNarrow {
                self.reconcileLayoutImmediately()
            }
        })
    }

    /// Defensively hides the floating overlay drawer before narrow (`< 600pt`) transitions (e.g. Duo
    /// fold `951×669 -> 466×678`) and invalidates the cached layout key so cancelled resizes restore cleanly.
    @discardableResult
    func convergeForNarrowTransitionIfNeeded(targetSize: CGSize) -> Bool {
        guard !isUsingBookArrangement,
              HCDuoHomeLayoutPolicy.shouldCollapseForNarrowTransition(targetSize: targetSize) else {
            return false
        }
        lastAppliedLayoutKey = ""
        applyDrawerVisualState(open: false, animated: false)
        return true
    }

    // MARK: - Public Update Surface

    func updateContent(primary: AnyView, secondary: AnyView) {
        primaryHost.rootView = primary
        secondaryHost.rootView = secondary
    }

    func applyConfiguration(_ next: Configuration) {
        guard next != configuration else { return }
        configuration = next
        guard isViewLoaded else { return }
        layoutColumns()
    }

    func applyPaletteBackgrounds(sidebar: UIColor, detail: UIColor, isDark: Bool = false) {
        pendingSidebarColor = sidebar
        pendingDetailColor = detail
        pendingIsDark = isDark
        guard isViewLoaded else { return }
        if lastAppliedDetailColor != detail {
            lastAppliedDetailColor = detail
            view.backgroundColor = detail
            secondaryHost.view.backgroundColor = detail
            secondaryNav.view.backgroundColor = detail
            if isUsingBookArrangement {
                foldHost?.controller.view.backgroundColor = detail
            }
        }
        if lastAppliedSidebarColor != sidebar || lastAppliedIsDark != isDark {
            lastAppliedSidebarColor = sidebar
            lastAppliedIsDark = isDark
            applyDrawerMaterialIfNeeded(force: true)
            if !isUsingBookArrangement, isDrawerVisuallyOpen, activeDrawerDragOpening == nil {
                scrimView.alpha = targetScrimAlpha
            }
        }
    }

    /// Processes a hinge update through the `0.035 rad` micro-jitter deadzone before notifying the shell.
    func receiveHingeState(_ state: HCDuoHingeState) {
        guard HCDuoFoldPosturePolicy.shouldReportHingeChange(
            from: lastReportedHingeState,
            to: state
        ) else {
            return
        }
        lastReportedHingeState = state
        DispatchQueue.main.async { [weak self] in
            self?.onHingeStateChange?(state)
        }
    }

    /// Forces a layout reconciliation pass (used after window attachment and in deterministic unit tests).
    func reconcileLayoutImmediately() {
        guard isViewLoaded else { return }
        lastAppliedLayoutKey = ""
        layoutColumns()
    }

    // MARK: - Drawer Chrome & Material

    var targetScrimAlpha: CGFloat {
        pendingIsDark ? 0.42 : 0.22
    }

    private func configureDrawerChrome() {
        scrimView.backgroundColor = .black
        scrimView.alpha = 0
        scrimView.isHidden = true
        scrimView.isUserInteractionEnabled = false
        scrimView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(scrimView)

        drawerShadowView.backgroundColor = .clear
        drawerShadowView.layer.shadowColor = UIColor.black.cgColor
        drawerShadowView.layer.shadowOffset = CGSize(width: 0, height: 10)
        drawerShadowView.layer.shadowRadius = 24
        view.addSubview(drawerShadowView)

        drawerChromeView.backgroundColor = .clear
        drawerChromeView.clipsToBounds = true
        drawerChromeView.layer.cornerRadius = HCDuoHomeLayoutPolicy.drawerCornerRadius
        drawerChromeView.layer.cornerCurve = .continuous
        drawerChromeView.layer.borderWidth = 0.5
        drawerChromeView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        drawerShadowView.addSubview(drawerChromeView)

        drawerGlassView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        drawerChromeView.addSubview(drawerGlassView)

        drawerTintView.isUserInteractionEnabled = false
        drawerTintView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        drawerGlassView.contentView.addSubview(drawerTintView)
    }

    private func applyDrawerMaterialIfNeeded(force: Bool = false) {
        guard isViewLoaded else { return }
        let reduceTransparency = isReduceTransparencyEnabled()
        if !force,
           lastAppliedReduceTransparency == reduceTransparency,
           lastAppliedGlassInBookMode == isUsingBookArrangement {
            return
        }
        lastAppliedReduceTransparency = reduceTransparency
        lastAppliedGlassInBookMode = isUsingBookArrangement

        if isUsingBookArrangement {
            primaryHost.view.backgroundColor = pendingSidebarColor
            primaryNav.view.backgroundColor = pendingSidebarColor
            return
        }

        drawerShadowView.layer.shadowOpacity = pendingIsDark ? 0.36 : 0.16
        drawerChromeView.layer.borderColor = (
            pendingIsDark
                ? UIColor.white.withAlphaComponent(0.14)
                : UIColor.black.withAlphaComponent(0.08)
        ).cgColor

        if reduceTransparency {
            drawerGlassView.effect = nil
            drawerTintView.backgroundColor = pendingSidebarColor
            primaryHost.view.backgroundColor = pendingSidebarColor
            primaryNav.view.backgroundColor = pendingSidebarColor
        } else {
            if #available(iOS 26.0, *) {
                let glass = UIGlassEffect(style: .regular)
                glass.tintColor = pendingSidebarColor.withAlphaComponent(pendingIsDark ? 0.72 : 0.76)
                drawerGlassView.effect = glass
                drawerTintView.backgroundColor = .clear
            } else {
                drawerGlassView.effect = UIBlurEffect(style: .systemChromeMaterial)
                drawerTintView.backgroundColor = pendingSidebarColor.withAlphaComponent(pendingIsDark ? 0.65 : 0.72)
            }
            primaryHost.view.backgroundColor = .clear
            primaryNav.view.backgroundColor = .clear
        }
    }

    private func resolvedDrawerWidth(for containerWidth: CGFloat) -> CGFloat {
        HCDuoHomeLayoutPolicy.floatingDrawerWidth(
            requestedWidth: configuration.preferredPrimaryColumnWidth,
            containerWidth: containerWidth,
            minWidth: configuration.minPrimaryColumnWidth,
            maxWidth: configuration.maxPrimaryColumnWidth
        )
    }

    func drawerOpenFrame() -> CGRect {
        let bounds = view.bounds
        let edge = HCDuoHomeLayoutPolicy.drawerEdgeInset
        let width = resolvedDrawerWidth(for: bounds.width)
        let top = max(edge, view.safeAreaInsets.top + 4)
        let bottom = max(edge, view.safeAreaInsets.bottom + 4)
        let height = max(0, bounds.height - top - bottom)
        let isRTL = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        let x = isRTL ? max(edge, bounds.width - edge - width) : edge
        return CGRect(x: x, y: top, width: width, height: height)
    }

    func drawerClosedTranslationX(drawerWidth: CGFloat) -> CGFloat {
        let travel = drawerWidth + HCDuoHomeLayoutPolicy.drawerEdgeInset + 28
        let isRTL = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        return isRTL ? travel : -travel
    }

    private func layoutOverlayDrawerChrome() {
        scrimView.frame = view.bounds
        let targetFrame = drawerOpenFrame()
        drawerShadowView.transform = .identity
        drawerShadowView.frame = targetFrame
        drawerShadowView.layer.shadowPath = UIBezierPath(
            roundedRect: drawerShadowView.bounds,
            cornerRadius: HCDuoHomeLayoutPolicy.drawerCornerRadius
        ).cgPath
        drawerChromeView.frame = drawerShadowView.bounds
        drawerGlassView.frame = drawerChromeView.bounds
        drawerTintView.frame = drawerGlassView.contentView.bounds
        primaryNav.view.frame = drawerGlassView.contentView.bounds

        if activeDrawerDragOpening != nil {
            applyDrawerDragProgress(activeDrawerDragProgress)
        } else if isDrawerVisuallyOpen {
            drawerShadowView.transform = .identity
        } else {
            drawerShadowView.transform = CGAffineTransform(
                translationX: drawerClosedTranslationX(drawerWidth: targetFrame.width),
                y: 0
            )
        }
    }

    func applyDrawerVisualState(open: Bool, animated: Bool, initialVelocity: CGFloat = 0) {
        isDrawerVisuallyOpen = open
        drawerAnimationGeneration &+= 1
        let generation = drawerAnimationGeneration

        let drawerWidth = drawerOpenFrame().width
        let targetTransform = open
            ? CGAffineTransform.identity
            : CGAffineTransform(translationX: drawerClosedTranslationX(drawerWidth: drawerWidth), y: 0)
        let targetAlpha: CGFloat = open ? targetScrimAlpha : 0

        if open {
            scrimView.isHidden = false
            scrimView.isUserInteractionEnabled = true
            drawerShadowView.isHidden = false
            drawerShadowView.isUserInteractionEnabled = true
        } else {
            scrimView.isUserInteractionEnabled = false
            drawerShadowView.isUserInteractionEnabled = false
        }

        let commit = {
            self.drawerShadowView.transform = targetTransform
            self.scrimView.alpha = targetAlpha
        }
        let finalize: (Bool) -> Void = { [weak self] _ in
            guard let self, self.drawerAnimationGeneration == generation else { return }
            if !self.isDrawerVisuallyOpen && self.activeDrawerDragOpening == nil {
                self.scrimView.isHidden = true
                self.drawerShadowView.isHidden = true
            }
        }

        if animated, !isReduceMotionEnabled() {
            UIView.animate(
                springDuration: 0.32,
                bounce: 0,
                initialSpringVelocity: min(max(initialVelocity, -12), 12),
                animations: commit,
                completion: finalize
            )
        } else {
            commit()
            finalize(true)
        }
    }

    private static func isViewVisuallyDrawnInHierarchy(_ candidateView: UIView, upTo root: UIView) -> Bool {
        var current: UIView? = candidateView
        while let node = current {
            if node.isHidden || node.alpha <= 0.01 || node.layer.opacity <= 0.01 {
                return false
            }
            if node === root { return true }
            current = node.superview
        }
        return true
    }

    // MARK: - Layout & Lossless Book Posture Migration

    private func invalidateLayout() {
        lastAppliedLayoutKey = ""
        if isViewLoaded {
            view.setNeedsLayout()
        }
    }

    private func resolvedMode(for size: CGSize) -> HCDuoHomeMode {
        let isRegular = configuration.isRegularWidthOverride
            ?? (traitCollection.horizontalSizeClass == .regular)
        if size.width <= 0 || size.height <= 0 {
            if isRegular, configuration.isBookPosture, foldHost != nil {
                return .book
            }
            return isRegular ? .wide : .compact
        }
        return HCDuoHomeLayoutPolicy.resolveMode(
            size: size,
            isRegularWidth: isRegular,
            isBookPosture: configuration.isBookPosture,
            supportsBookArrangement: foldHost != nil,
            previousMode: activeMode,
            preserveCommittedBookArrangement: isUsingBookArrangement
        )
    }

    private func layoutColumns() {
        guard isViewLoaded, !isUpdatingLayout else { return }
        let mode = resolvedMode(for: view.bounds.size)
        let drawerWidth = resolvedDrawerWidth(for: view.bounds.width)
        let layoutKey = "\(mode.rawValue):\(configuration.isSidebarCollapsed):\(Int(drawerWidth)):\(Int(configuration.creaseInsets.primaryTrailing))"
        guard layoutKey != lastAppliedLayoutKey else { return }

        lastAppliedLayoutKey = layoutKey
        isUpdatingLayout = true
        defer { isUpdatingLayout = false }

        let targetBook = mode.usesBookArrangement && foldHost != nil
        let migratingContainer = targetBook != isUsingBookArrangement
        let previousFrames = migratingContainer ? visiblePaneFrames() : []
        if migratingContainer {
            lastVisiblePaneFrameCount = previousFrames.count
        }

        activeMode = mode
        if migratingContainer {
            setBookArrangementActive(targetBook)
        }

        if isUsingBookArrangement {
            placeFoldPanes()
            applyCreaseInsets(configuration.creaseInsets)
        } else {
            applyCreaseInsets(.zero)
            if secondaryNav.view.frame != view.bounds {
                secondaryNav.view.frame = view.bounds
            }
            layoutOverlayDrawerChrome()
            let desiredOpen = !configuration.isSidebarCollapsed && mode != .compact
            if activeDrawerDragOpening == nil {
                let shouldAnimateDrawer = !migratingContainer && view.window != nil
                applyDrawerVisualState(open: desiredOpen, animated: shouldAnimateDrawer)
            }
        }

        if !previousFrames.isEmpty {
            animatePaneFrames(from: previousFrames)
        }
    }

    private func setBookArrangementActive(_ active: Bool) {
        guard active != isUsingBookArrangement, let foldHost else { return }
        activeDrawerDragOpening = nil

        if active {
            scrimView.isHidden = true
            scrimView.isUserInteractionEnabled = false
            drawerShadowView.isHidden = true
            drawerShadowView.isUserInteractionEnabled = false
            release(primaryNav)
            release(secondaryNav)
            isUsingBookArrangement = true
            foldHost.controller.view.backgroundColor = pendingDetailColor
            adopt(foldHost.controller, in: view, at: 0)
            applyDrawerMaterialIfNeeded(force: true)
        } else {
            foldHost.show(leading: nil, trailing: nil)
            foldPlaced = false
            release(foldHost.controller)
            isUsingBookArrangement = false
            adopt(secondaryNav, in: view, at: 0)
            adopt(primaryNav, in: drawerGlassView.contentView)
            view.bringSubviewToFront(scrimView)
            view.bringSubviewToFront(drawerShadowView)
            applyDrawerMaterialIfNeeded(force: true)
        }
    }

    private func placeFoldPanes() {
        guard let foldHost, !foldPlaced else { return }
        foldHost.show(leading: primaryNav, trailing: secondaryNav)
        foldPlaced = true
    }

    private func applyCreaseInsets(_ crease: HCDuoCreaseInsets) {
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

    /// Captures live pane frames in this controller's coordinate space immediately prior to
    /// migrating panes between the floating overlay drawer and `UIArrangementViewController(.split)`.
    /// Converts presentation-layer coordinates within the presentation hierarchy when reversing an
    /// active glide animation so rapid Book ⇄ wide flips continue seamlessly without jumping.
    func visiblePaneFrames() -> [(UIView, CGRect)] {
        guard isViewLoaded, view.window != nil, !isReduceMotionEnabled() else { return [] }
        let containerLayer = view.layer.presentation() ?? view.layer
        return [primaryNav, secondaryNav].compactMap { controller in
            guard let paneView = controller.viewIfLoaded,
                  paneView.window != nil,
                  Self.isViewVisuallyDrawnInHierarchy(paneView, upTo: view) else {
                return nil
            }
            let frame: CGRect
            if paneView.layer.animationKeys()?.contains(HCDuoBookGlideAnimator.animationKey) == true,
               let presentation = paneView.layer.presentation() {
                let converted = containerLayer.convert(presentation.bounds, from: presentation)
                if converted.origin.x.isFinite,
                   converted.origin.y.isFinite,
                   converted.width.isFinite,
                   converted.height.isFinite,
                   converted.width > 0,
                   converted.height > 0 {
                    frame = converted
                } else {
                    frame = paneView.convert(paneView.bounds, to: view)
                }
            } else {
                frame = paneView.convert(paneView.bounds, to: view)
            }
            guard frame.width > 0, frame.height > 0, frame.intersects(view.bounds) else {
                return nil
            }
            return (paneView, frame)
        }
    }

    private func animatePaneFrames(from frames: [(UIView, CGRect)]) {
        guard !frames.isEmpty else { return }
        if isUsingBookArrangement {
            foldHost?.controller.view.setNeedsLayout()
        } else {
            secondaryNav.view.setNeedsLayout()
            drawerShadowView.setNeedsLayout()
        }
        view.layoutIfNeeded()
        if isUsingBookArrangement {
            foldHost?.controller.view.layoutIfNeeded()
        }
        let animatedCount = HCDuoBookGlideAnimator.glide(
            frames,
            in: view,
            reduceMotionEnabled: isReduceMotionEnabled()
        )
        lastGlideAnimatedPaneCount = animatedCount
        if animatedCount > 0 {
            totalGlideTriggerCount += 1
        }
    }

    private func adopt(_ controller: UIViewController, in container: UIView, at index: Int? = nil) {
        addChild(controller)
        if let index {
            container.insertSubview(controller.view, at: index)
        } else {
            container.addSubview(controller.view)
        }
        controller.view.frame = container.bounds
        controller.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        controller.didMove(toParent: self)
    }

    private func release(_ controller: UIViewController) {
        guard controller.parent != nil else { return }
        controller.willMove(toParent: nil)
        controller.view.removeFromSuperview()
        controller.removeFromParent()
    }
}

#endif
