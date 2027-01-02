#if canImport(UIKit)
import CoreGraphics
import Foundation
import HappyClawCore
import HappyClawKit
import QuartzCore
import SwiftUI
import Testing
import UIKit
@testable import HappyClawFeatures

private final class FLP561StubCredentialStore: CredentialStoring, @unchecked Sendable {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func clear() {}
}

/// Deterministic symmetric 50/50 split test arrangement controller matching `UIArrangementViewController(.split)`
/// geometry in headless simulator windows (where the simulator does not expose a physical hinge crease).
@MainActor
private final class MockSymmetricBookArrangementController: UIViewController {
    var primaryChild: UIViewController?
    var secondaryChild: UIViewController?
    var onLayout: (@MainActor () -> Void)?

    func setPlacement(leading: UIViewController?, trailing: UIViewController?) {
        detach(primaryChild)
        detach(secondaryChild)
        primaryChild = leading
        secondaryChild = trailing
        attach(leading)
        attach(trailing)
        view.setNeedsLayout()
    }

    private func detach(_ child: UIViewController?) {
        guard let child, child.parent === self else { return }
        child.willMove(toParent: nil)
        child.view.removeFromSuperview()
        child.removeFromParent()
    }

    private func attach(_ child: UIViewController?) {
        guard let child else { return }
        addChild(child)
        view.addSubview(child.view)
        child.didMove(toParent: self)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let halfWidth = view.bounds.width * 0.5
        primaryChild?.view.frame = CGRect(x: 0, y: 0, width: halfWidth, height: view.bounds.height)
        secondaryChild?.view.frame = CGRect(x: halfWidth, y: 0, width: view.bounds.width - halfWidth, height: view.bounds.height)
        onLayout?()
    }
}

@Suite("FLP-502 · HCDuoHomeController zero-UISplitViewController overlay drawer, live pane migration & spring glide")
@MainActor
struct FLP502DuoHomeControllerIOSTests {
    private func activeWindowScene() throws -> UIWindowScene {
        try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    }

    private func containsAnySplitViewController(in root: UIViewController) -> Bool {
        var stack: [UIViewController] = [root]
        while let next = stack.popLast() {
            if next is UISplitViewController {
                return true
            }
            stack.append(contentsOf: next.children)
        }
        return false
    }

    @Test("Zero UISplitViewController, full-width non-compressing chat under overlay drawer, lossless wide ⇄ book ⇄ tall identity (===), and CASpringAnimation glide")
    func livePaneIdentityVisibleFramesAndGlideAnimation() throws {
        let scene = try activeWindowScene()
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 951, height: 669)

        let mockArrangement = MockSymmetricBookArrangementController()
        let initialConfig = HCDuoHomeController.Configuration(
            isBookPosture: false,
            isSidebarCollapsed: false,
            preferredPrimaryColumnWidth: 316,
            minPrimaryColumnWidth: 280,
            maxPrimaryColumnWidth: 340,
            creaseInsets: .zero,
            isRegularWidthOverride: true
        )
        let controller = HCDuoHomeController(
            primary: AnyView(Text("Sidebar").frame(maxWidth: .infinity, maxHeight: .infinity)),
            secondary: AnyView(Text("Chat").frame(maxWidth: .infinity, maxHeight: .infinity)),
            configuration: initialConfig,
            installsSystemHingeInteraction: false,
            foldHostFactory: { onLayout in
                mockArrangement.onLayout = onLayout
                return HCDuoFoldHost(controller: mockArrangement) { leading, trailing in
                    mockArrangement.setPlacement(leading: leading, trailing: trailing)
                }
            }
        )
        controller.isReduceMotionEnabled = { false }

        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()
        controller.reconcileLayoutImmediately()
        window.layoutIfNeeded()
        defer {
            window.rootViewController = nil
            window.isHidden = true
        }

        // Capture original live controller & view identities.
        let originalPrimaryHost = controller.primaryHost
        let originalSecondaryHost = controller.secondaryHost
        let originalPrimaryNav = controller.primaryNav
        let originalSecondaryNav = controller.secondaryNav

        // 0. Zero UISplitViewController invariant across the entire controller tree.
        #expect(!containsAnySplitViewController(in: controller))
        #expect(controller.activeMode == .wide)
        #expect(!controller.isUsingBookArrangement)

        // 1. Floating overlay drawer open: secondary chat stays 100% full width (never compressed!).
        #expect(controller.secondaryNav.view.frame == controller.view.bounds)
        #expect(controller.secondaryHost.view.frame.width == controller.view.bounds.width)
        #expect(!controller.drawerShadowView.isHidden)
        #expect(controller.drawerShadowView.transform == .identity)
        #expect(controller.drawerShadowView.frame.width == 316)

        // Collapsing overlay drawer keeps secondary chat identically 100% full width (zero reflow).
        var collapsedConfig = initialConfig
        collapsedConfig.isSidebarCollapsed = true
        controller.isReduceMotionEnabled = { true }
        controller.applyConfiguration(collapsedConfig)
        window.layoutIfNeeded()
        #expect(controller.secondaryNav.view.frame == controller.view.bounds)
        #expect(controller.secondaryHost.view.frame.width == controller.view.bounds.width)
        #expect(controller.drawerShadowView.isHidden)

        // Re-open drawer with motion enabled before migrating to Book Posture.
        controller.isReduceMotionEnabled = { false }
        controller.applyConfiguration(initialConfig)
        window.layoutIfNeeded()

        // Pre-migration live pane frames must capture both visible panes.
        let preBookFrames = controller.visiblePaneFrames()
        #expect(preBookFrames.count == 2)

        // 2. Migrate wide -> book (951×669, full-width + overlay drawer -> 475.5/475.5): identity intact + glide triggered.
        var bookConfig = initialConfig
        bookConfig.isBookPosture = true
        bookConfig.creaseInsets = HCDuoCreaseInsets(primaryTrailing: 12, secondaryLeading: 12)
        controller.applyConfiguration(bookConfig)
        window.layoutIfNeeded()

        #expect(!containsAnySplitViewController(in: controller))
        #expect(controller.activeMode == .book)
        #expect(controller.isUsingBookArrangement)
        #expect(controller.primaryHost === originalPrimaryHost)
        #expect(controller.secondaryHost === originalSecondaryHost)
        #expect(controller.primaryNav === originalPrimaryNav)
        #expect(controller.secondaryNav === originalSecondaryNav)
        #expect(controller.lastVisiblePaneFrameCount == 2)
        #expect(controller.lastGlideAnimatedPaneCount >= 1)
        #expect(controller.totalGlideTriggerCount == 1)

        // Verify presentation-layer CASpringAnimation parameters and identity view transform.
        let animatedPane = [controller.primaryNav.view, controller.secondaryNav.view].compactMap { pane -> CASpringAnimation? in
            pane?.layer.animation(forKey: HCDuoBookGlideAnimator.animationKey) as? CASpringAnimation
        }.first
        let spring = try #require(animatedPane, "Expected live presentation-layer CASpringAnimation on migrated pane")
        #expect(spring.mass == 1.0)
        #expect(spring.stiffness == 280)
        #expect(spring.damping == 33.5)
        #expect(controller.primaryNav.view.transform == .identity)
        #expect(controller.secondaryNav.view.transform == .identity)

        // Crease safe insets applied on both panes in Book Posture.
        #expect(controller.primaryHost.additionalSafeAreaInsets.right == 12 || controller.primaryHost.additionalSafeAreaInsets.left == 12)
        #expect(controller.secondaryHost.additionalSafeAreaInsets.left == 12 || controller.secondaryHost.additionalSafeAreaInsets.right == 12)

        // 3. Migrate book -> wide: same live hosts + second spring glide + full-width chat restored + crease insets reset.
        controller.applyConfiguration(initialConfig)
        window.layoutIfNeeded()

        #expect(!containsAnySplitViewController(in: controller))
        #expect(controller.activeMode == .wide)
        #expect(!controller.isUsingBookArrangement)
        #expect(controller.secondaryNav.view.frame == controller.view.bounds)
        #expect(controller.primaryHost === originalPrimaryHost)
        #expect(controller.secondaryHost === originalSecondaryHost)
        #expect(controller.totalGlideTriggerCount == 2)
        #expect(controller.primaryHost.additionalSafeAreaInsets == .zero)
        #expect(controller.secondaryHost.additionalSafeAreaInsets == .zero)

        // 4. Rotate wide -> tall (669×951): same live hosts, full-width detail, floating overlay drawer.
        window.frame = CGRect(x: 0, y: 0, width: 669, height: 951)
        var tallConfig = initialConfig
        tallConfig.preferredPrimaryColumnWidth = 280
        tallConfig.isSidebarCollapsed = true
        controller.applyConfiguration(tallConfig)
        window.layoutIfNeeded()
        controller.reconcileLayoutImmediately()
        window.layoutIfNeeded()

        #expect(!containsAnySplitViewController(in: controller))
        #expect(controller.activeMode == .tall)
        #expect(!controller.isUsingBookArrangement)
        #expect(controller.secondaryNav.view.frame == controller.view.bounds)
        #expect(controller.primaryHost === originalPrimaryHost)
        #expect(controller.secondaryHost === originalSecondaryHost)

        // 5. Reduce Motion suppresses glide animations while still preserving live pane identity.
        window.frame = CGRect(x: 0, y: 0, width: 951, height: 669)
        controller.isReduceMotionEnabled = { true }
        controller.applyConfiguration(bookConfig)
        window.layoutIfNeeded()
        #expect(controller.activeMode == .book)
        #expect(controller.primaryHost === originalPrimaryHost)
        #expect(controller.secondaryHost === originalSecondaryHost)
        #expect(controller.totalGlideTriggerCount == 2)
    }

    @Test("Hinge observer filters 0.035 rad jitter and live window UITextView focus defers Book Posture swap")
    func hingeDeadzoneAndLiveWindowTextInputProtection() async throws {
        let scene = try activeWindowScene()
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 951, height: 669)

        let probe = HCDuoWindowModalProbeBox()
        let controller = HCDuoHomeController(
            primary: AnyView(Color.clear),
            secondary: AnyView(Color.clear),
            configuration: .init(isRegularWidthOverride: true),
            installsSystemHingeInteraction: false
        )
        controller.modalProbe = probe
        var reportedHinges: [HCDuoHingeState] = []
        controller.onHingeStateChange = { state in
            reportedHinges.append(state)
        }

        window.rootViewController = controller
        window.isHidden = false
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        defer {
            window.rootViewController = nil
            window.isHidden = true
        }

        #expect(probe.window === window)
        #expect(!containsAnySplitViewController(in: controller))

        // Live focused UITextView inside this window defers posture swap until focus ends.
        let textView = UITextView(frame: CGRect(x: 0, y: 0, width: 200, height: 44))
        controller.view.addSubview(textView)
        _ = textView.becomeFirstResponder()
        #expect(probe.hasActiveTextInputOrIME)
        probe.latestDesiredBookPosture = true
        #expect(!probe.resolvedNextPosture(currentBookPosture: false))

        textView.resignFirstResponder()
        textView.removeFromSuperview()
        #expect(!probe.hasActiveTextInputOrIME)
        #expect(probe.resolvedNextPosture(currentBookPosture: false))

        // Hinge deadzone: micro-jitter < 0.035 rad is suppressed; status change and >= 0.035 rad pass through.
        controller.receiveHingeState(HCDuoHingeState(status: .partiallyOpen, angleRadians: 1.50))
        controller.receiveHingeState(HCDuoHingeState(status: .partiallyOpen, angleRadians: 1.52)) // suppressed (< 0.035)
        controller.receiveHingeState(HCDuoHingeState(status: .partiallyOpen, angleRadians: 1.55)) // forwarded (>= 0.035)
        controller.receiveHingeState(HCDuoHingeState(status: .fullyOpen, angleRadians: 1.555))    // forwarded (status changed)

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
        try #require(reportedHinges.count == 3)
        #expect(reportedHinges[0] == HCDuoHingeState(status: .partiallyOpen, angleRadians: 1.50))
        #expect(reportedHinges[1] == HCDuoHingeState(status: .partiallyOpen, angleRadians: 1.55))
        #expect(reportedHinges[2] == HCDuoHingeState(status: .fullyOpen, angleRadians: 1.555))
    }

    @Test("Real iOS 27.1+ UIArrangementViewController book host adopts live panes without rebuilding hosts or mounting UISplitViewController")
    func realIOS27ArrangementControllerPreservesLiveHosts() throws {
        #if compiler(>=6.4)
        guard #available(iOS 27.1, *) else { return }
        let scene = try activeWindowScene()
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 951, height: 669)

        let controller = HCDuoHomeController(
            primary: AnyView(Text("Sidebar")),
            secondary: AnyView(Text("Chat")),
            configuration: .init(
                isBookPosture: false,
                isSidebarCollapsed: false,
                preferredPrimaryColumnWidth: 316,
                isRegularWidthOverride: true
            ),
            installsSystemHingeInteraction: false
        )
        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()
        defer {
            window.rootViewController = nil
            window.isHidden = true
        }

        let originalPrimary = controller.primaryHost
        let originalSecondary = controller.secondaryHost
        #expect(!containsAnySplitViewController(in: controller))

        var bookConfig = controller.configuration
        bookConfig.isBookPosture = true
        bookConfig.creaseInsets = HCDuoCreaseInsets(primaryTrailing: 12, secondaryLeading: 12)
        controller.applyConfiguration(bookConfig)
        window.layoutIfNeeded()

        #expect(!containsAnySplitViewController(in: controller))
        #expect(controller.isUsingBookArrangement)
        #expect(controller.activeMode == .book)
        #expect(controller.primaryHost === originalPrimary)
        #expect(controller.secondaryHost === originalSecondary)

        var flatConfig = bookConfig
        flatConfig.isBookPosture = false
        flatConfig.creaseInsets = .zero
        controller.applyConfiguration(flatConfig)
        window.layoutIfNeeded()

        #expect(!containsAnySplitViewController(in: controller))
        #expect(!controller.isUsingBookArrangement)
        #expect(controller.activeMode == .wide)
        #expect(controller.secondaryNav.view.frame == controller.view.bounds)
        #expect(controller.primaryHost === originalPrimary)
        #expect(controller.secondaryHost === originalSecondary)
        #endif
    }

    @Test("Deferred Book rotation keeps live Book arrangement intact, cancelled narrow transition restores overlay drawer, and Reduce Transparency falls back to opaque sidebar")
    func deferredBookRotationCancelledNarrowTransitionAndCoalescedDisplayMode() throws {
        let scene = try activeWindowScene()
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 951, height: 669)

        let mockArrangement = MockSymmetricBookArrangementController()
        let wideConfig = HCDuoHomeController.Configuration(
            isBookPosture: false,
            isSidebarCollapsed: false,
            preferredPrimaryColumnWidth: 316,
            minPrimaryColumnWidth: 280,
            maxPrimaryColumnWidth: 340,
            creaseInsets: .zero,
            isRegularWidthOverride: true
        )
        let controller = HCDuoHomeController(
            primary: AnyView(Text("Sidebar")),
            secondary: AnyView(Text("Chat")),
            configuration: wideConfig,
            installsSystemHingeInteraction: false,
            foldHostFactory: { onLayout in
                mockArrangement.onLayout = onLayout
                return HCDuoFoldHost(controller: mockArrangement) { leading, trailing in
                    mockArrangement.setPlacement(leading: leading, trailing: trailing)
                }
            }
        )
        controller.isReduceMotionEnabled = { true }

        window.rootViewController = controller
        window.isHidden = false
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        controller.reconcileLayoutImmediately()
        window.layoutIfNeeded()
        defer {
            window.rootViewController = nil
            window.isHidden = true
        }

        // 1. Cancelled narrow transition (aborted 466×678 fold): hides overlay drawer defensively,
        //    then reconciling on unchanged 951×669 bounds restores the floating drawer cleanly.
        #expect(!controller.drawerShadowView.isHidden)
        #expect(controller.convergeForNarrowTransitionIfNeeded(targetSize: CGSize(width: 466, height: 678)))
        #expect(controller.drawerShadowView.isHidden)
        controller.reconcileLayoutImmediately()
        #expect(!controller.drawerShadowView.isHidden)
        #expect(controller.secondaryNav.view.frame == controller.view.bounds)

        // 2. Reduce Transparency AND app-level Reduce Glass Effects both cleanly remove glass effect,
        //    while iOS 26+ native UIGlassEffect runs with nil opaque tint, zero manual border, and zero manual shadow (FLP-533).
        controller.isReduceTransparencyEnabled = { false }
        controller.applyPaletteBackgrounds(
            sidebar: .secondarySystemGroupedBackground,
            detail: .systemBackground,
            isDark: false,
            reduceGlassEffects: true
        )
        #expect(controller.drawerGlassView.effect == nil)
        #expect(controller.drawerChromeView.layer.borderWidth == 0.5)
        #expect(controller.drawerShadowView.layer.shadowOpacity > 0)
        #expect(controller.targetScrimAlpha == HCDuoHomeLayoutPolicy.drawerLightScrimAlpha)

        controller.applyPaletteBackgrounds(
            sidebar: .secondarySystemGroupedBackground,
            detail: .systemBackground,
            isDark: true,
            reduceGlassEffects: false
        )
        #expect(controller.drawerGlassView.effect != nil)
        #expect(controller.targetScrimAlpha == HCDuoHomeLayoutPolicy.drawerDarkScrimAlpha)
        if #available(iOS 26.0, *) {
            let glass = try #require(controller.drawerGlassView.effect as? UIGlassEffect)
            #expect(glass.tintColor == nil, "Native floating drawer UIGlassEffect must not paint opaque tint")
            #expect(controller.drawerChromeView.layer.borderWidth == 0)
            #expect(controller.drawerShadowView.layer.shadowOpacity == 0)
        }

        controller.isReduceTransparencyEnabled = { true }
        controller.view.setNeedsLayout()
        window.layoutIfNeeded()
        #expect(controller.drawerGlassView.effect == nil)
        #expect(controller.drawerChromeView.layer.borderWidth == 0.5)
        #expect(controller.drawerShadowView.layer.shadowOpacity > 0)

        // 2b. Closing the drawer resigns any focused sidebar search text field so an invisible field
        //     never leaves the keyboard attached or indefinitely defers Book Posture.
        let probe = HCDuoWindowModalProbeBox()
        controller.modalProbe = probe
        let sidebarSearchField = UITextField(frame: CGRect(x: 16, y: 16, width: 200, height: 34))
        controller.primaryNav.view.addSubview(sidebarSearchField)
        _ = sidebarSearchField.becomeFirstResponder()
        #expect(sidebarSearchField.isFirstResponder)
        #expect(probe.hasActiveTextInputOrIME)

        var collapsedConfig = wideConfig
        collapsedConfig.isSidebarCollapsed = true
        controller.applyConfiguration(collapsedConfig)
        window.layoutIfNeeded()
        #expect(!sidebarSearchField.isFirstResponder, "Closing overlay drawer must resign hidden sidebar search focus")
        #expect(!probe.hasActiveTextInputOrIME, "Resigned hidden search field must not indefinitely defer Book Posture")
        sidebarSearchField.removeFromSuperview()

        controller.applyConfiguration(wideConfig)
        window.layoutIfNeeded()

        // 3. Deferred Book Posture across wide (951×669) -> tall regular (669×951):
        //    while shell keeps `isBookPosture == true` (e.g. active IME/modal), controller MUST keep
        //    Book arrangement mounted instead of tearing panes out of the window.
        var bookConfig = wideConfig
        bookConfig.isBookPosture = true
        controller.applyConfiguration(bookConfig)
        window.layoutIfNeeded()
        #expect(controller.isUsingBookArrangement)
        #expect(controller.activeMode == .book)

        let originalPrimaryHost = controller.primaryHost
        let originalSecondaryHost = controller.secondaryHost

        window.frame = CGRect(x: 0, y: 0, width: 669, height: 951)
        window.layoutIfNeeded()
        controller.reconcileLayoutImmediately()
        #expect(controller.isUsingBookArrangement, "Deferred Book Posture must hold Book arrangement across tall rotation")
        #expect(controller.activeMode == .book)
        #expect(controller.secondaryHost.view.window === window)

        // Once shell releases deferral (`isBookPosture = false`), migrates cleanly to `.tall` with same live hosts.
        var tallConfig = wideConfig
        tallConfig.isBookPosture = false
        controller.applyConfiguration(tallConfig)
        window.layoutIfNeeded()
        #expect(!controller.isUsingBookArrangement)
        #expect(controller.activeMode == .tall)
        #expect(controller.secondaryNav.view.frame == controller.view.bounds)
        #expect(controller.primaryHost === originalPrimaryHost)
        #expect(controller.secondaryHost === originalSecondaryHost)
    }

    @Test("HCShellPostureTransitionCoordinator replaces interrupted overlays cleanly, cleans up on completion, and respects Reduce Motion (FLP-553)")
    func shellPostureTransitionCoordinatorReplacesCancelsAndCleansUpSnapshots() async throws {
        let scene = try activeWindowScene()
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 669, height: 951)
        let rootVC = UIViewController()
        window.rootViewController = rootVC
        window.isHidden = false
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        defer {
            window.rootViewController = nil
            window.isHidden = true
        }

        let anchor = UIView(frame: .zero)
        rootVC.view.addSubview(anchor)

        var createdSnapshots: [UIView] = []
        let coordinator = HCShellPostureTransitionCoordinator()
        coordinator.anchorView = anchor
        coordinator.transitionDuration = 0.02
        coordinator.snapshotProvider = { hostWindow in
            let snap = UIView(frame: hostWindow.bounds)
            createdSnapshots.append(snap)
            return snap
        }

        // 1. Start fold transition: mounts snapshot #1 without mutating live root view transform.
        let startedFirst = coordinator.beginTransition(direction: .regularToCompact, reduceMotion: false)
        #expect(startedFirst)
        #expect(coordinator.hasActiveSnapshot)
        #expect(coordinator.triggeredTransitionCount == 1)
        #expect(coordinator.lastTriggeredDirection == .regularToCompact)
        #expect(createdSnapshots.count == 1)
        let firstSnapshot = createdSnapshots[0]
        #expect(firstSnapshot.superview === window)
        #expect(rootVC.view.transform == .identity)

        // 2. Immediately reverse to a longer-lived unfold before snapshot #1's completion fires:
        //    snapshot #1 detaches at once and its stale completion must NOT remove replacement snapshot #2.
        coordinator.transitionDuration = 0.50
        let startedSecond = coordinator.beginTransition(direction: .compactToRegular, reduceMotion: false)
        #expect(startedSecond)
        #expect(firstSnapshot.superview == nil)
        #expect(createdSnapshots.count == 2)
        let secondSnapshot = createdSnapshots[1]
        #expect(secondSnapshot.superview === window)
        #expect(coordinator.hasActiveSnapshot)
        #expect(coordinator.lastTriggeredDirection == .compactToRegular)

        // Yield past snapshot #1's 0.02s duration + 0.05s fallback to confirm generation fencing protects #2.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                continuation.resume()
            }
        }
        #expect(coordinator.hasActiveSnapshot)
        #expect(secondSnapshot.superview === window)

        // 3. Explicit cancellation detaches the live snapshot immediately.
        coordinator.cancelActiveTransition()
        #expect(secondSnapshot.superview == nil)
        #expect(!coordinator.hasActiveSnapshot)

        // 4. Completion cleans up automatically once the animation finishes.
        coordinator.transitionDuration = 0.02
        let startedThird = coordinator.beginTransition(direction: .regularToCompact, reduceMotion: false)
        #expect(startedThird)
        #expect(createdSnapshots.count == 3)
        let thirdSnapshot = createdSnapshots[2]
        #expect(thirdSnapshot.superview === window)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                continuation.resume()
            }
        }
        #expect(!coordinator.hasActiveSnapshot)
        #expect(thirdSnapshot.superview == nil)

        // 5. Reduce Motion skips mounting any snapshot overlay.
        let skipped = coordinator.beginTransition(direction: .compactToRegular, reduceMotion: true)
        #expect(!skipped)
        #expect(!coordinator.hasActiveSnapshot)
        #expect(createdSnapshots.count == 3)
    }

    @Test("FLP-561: Hidden navigation bar in floating drawer preserves left-edge interactive pop gesture and restores delegate cleanly")
    func primaryInteractivePopGestureSurvivesHiddenNavigationBarAndRestoresDelegate() throws {
        let scene = try activeWindowScene()
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 951, height: 669)

        let controller = HCDuoHomeController(
            primary: AnyView(Text("Sidebar")),
            secondary: AnyView(Text("Chat")),
            configuration: HCDuoHomeController.Configuration(
                isBookPosture: false,
                isSidebarCollapsed: false,
                isRegularWidthOverride: true
            ),
            installsSystemHingeInteraction: false
        )
        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()
        defer {
            window.rootViewController = nil
            window.isHidden = true
        }

        // 1. HCDuoHomeController.primaryNav keeps its nav bar hidden while gating interactive pop on stack depth > 1.
        #expect(controller.primaryNav.isNavigationBarHidden)
        let primaryPop = try #require(controller.primaryNav.interactivePopGestureRecognizer)
        let primaryPopDelegate = try #require(primaryPop.delegate)
        #expect(primaryPopDelegate is HCNavigationInteractivePopDelegate)
        #expect(primaryPop.isEnabled)
        #expect(controller.primaryCanGoBack() == false)
        #expect(primaryPopDelegate.gestureRecognizerShouldBegin?(primaryPop) == false)
        #expect(controller.isPrimaryInteractivePopGesture(primaryPop) == true)

        let pushedOnPrimary = UIViewController()
        controller.primaryNav.pushViewController(pushedOnPrimary, animated: false)
        #expect(controller.primaryCanGoBack() == true)
        #expect(primaryPopDelegate.gestureRecognizerShouldBegin?(primaryPop) == true)
        _ = controller.primaryNav.popToRootViewController(animated: false)
        #expect(controller.primaryCanGoBack() == false)
        #expect(primaryPopDelegate.gestureRecognizerShouldBegin?(primaryPop) == false)

        // 2. HCInteractivePopBridgeViewController enables swipe-back on an inner NavigationStack UINavigationController
        //    with hidden navigation bar (including initially disabled recognizers), and restores BOTH delegates
        //    and original `isEnabled` states cleanly on pop.
        let innerRoot = UIViewController()
        let innerNav = UINavigationController(rootViewController: innerRoot)
        innerNav.setNavigationBarHidden(true, animated: false)
        innerNav.loadViewIfNeeded()
        let innerPop = try #require(innerNav.interactivePopGestureRecognizer)
        let originalEdgeDelegate = innerPop.delegate
        innerPop.isEnabled = false
        var originalContentDelegate: (any UIGestureRecognizerDelegate)?
        var innerContentPop: UIGestureRecognizer?
        #if compiler(>=6.2)
        if #available(iOS 26.0, *), let contentPop = innerNav.interactiveContentPopGestureRecognizer {
            innerContentPop = contentPop
            originalContentDelegate = contentPop.delegate
            contentPop.isEnabled = false
        }
        #endif

        let destination = UIViewController()
        let bridge = HCInteractivePopBridgeViewController()
        destination.addChild(bridge)
        destination.view.addSubview(bridge.view)
        bridge.didMove(toParent: destination)
        innerNav.pushViewController(destination, animated: false)
        bridge.installIfNeeded()

        #expect(innerPop.isEnabled == true)
        #expect(innerPop.delegate is HCNavigationInteractivePopDelegate)
        #expect(innerPop.delegate?.gestureRecognizerShouldBegin?(innerPop) == true)
        if let innerContentPop {
            #expect(innerContentPop.isEnabled == true)
            #expect(innerContentPop.delegate is HCNavigationInteractivePopDelegate)
        }

        bridge.willMove(toParent: nil)
        bridge.view.removeFromSuperview()
        bridge.removeFromParent()
        #expect(innerPop.delegate === originalEdgeDelegate)
        #expect(innerPop.isEnabled == false)
        if let innerContentPop {
            #expect(innerContentPop.delegate === originalContentDelegate)
            #expect(innerContentPop.isEnabled == false)
        }
    }

    @Test("FLP-561: Hosted WorkspaceScopeSwitcherView keeps UINavigationController bar hidden when embedded in drawer and visible in standalone sheet")
    func embeddedWorkspaceSwitcherKeepsNavigationBarHiddenWhileSheetShowsBar() async throws {
        func findNavigationController(in root: UIViewController) -> UINavigationController? {
            var stack: [UIViewController] = [root]
            while let next = stack.popLast() {
                if let nav = next as? UINavigationController {
                    return nav
                }
                stack.append(contentsOf: next.children)
            }
            return nil
        }

        let scene = try activeWindowScene()
        let suiteName = "io.happyclaw.flp561.nav-visibility.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let environment = AppEnvironment(
            keychain: FLP561StubCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let store = environment.enterDemoSession().store
        let sceneSession = environment.makeSceneSession(isMainWindow: true)
        let feed = SessionFeedModel(store: store, sceneSession: sceneSession, promotePinned: true)
        let sidebar = WorkspaceSidebarProjection(
            store: store,
            account: sceneSession.accountSession,
            mode: .all,
            query: "",
            manualOpen: false
        )

        // 1. Embedded in drawer NavigationStack: navigation bar must remain hidden.
        let embeddedWindow = UIWindow(windowScene: scene)
        embeddedWindow.frame = CGRect(x: 0, y: 0, width: 316, height: 640)
        embeddedWindow.rootViewController = UIHostingController(
            rootView: NavigationStack {
                WorkspaceScopeSwitcherView(
                    store: store,
                    account: sceneSession.accountSession,
                    feed: feed,
                    scope: .all,
                    extraActions: [],
                    sidebar: sidebar,
                    embeddedInNavigationStack: true,
                    choose: { _ in }
                )
            }
            .environment(environment)
            .environment(store)
            .environment(sceneSession)
        )
        embeddedWindow.isHidden = false
        embeddedWindow.makeKeyAndVisible()
        embeddedWindow.layoutIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        embeddedWindow.layoutIfNeeded()
        defer {
            embeddedWindow.rootViewController = nil
            embeddedWindow.isHidden = true
        }
        let embeddedNav = try #require(
            embeddedWindow.rootViewController.flatMap { findNavigationController(in: $0) },
            "Embedded NavigationStack should host a UINavigationController"
        )
        #expect(embeddedNav.isNavigationBarHidden == true)

        // 2. Standalone sheet: owns its own NavigationStack with visible navigation bar.
        let sheetWindow = UIWindow(windowScene: scene)
        sheetWindow.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
        sheetWindow.rootViewController = UIHostingController(
            rootView: WorkspaceScopeSwitcherView(
                store: store,
                account: sceneSession.accountSession,
                feed: feed,
                scope: .all,
                extraActions: [],
                sidebar: sidebar,
                embeddedInNavigationStack: false,
                choose: { _ in }
            )
            .environment(environment)
            .environment(store)
            .environment(sceneSession)
        )
        sheetWindow.isHidden = false
        sheetWindow.makeKeyAndVisible()
        sheetWindow.layoutIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        sheetWindow.layoutIfNeeded()
        defer {
            sheetWindow.rootViewController = nil
            sheetWindow.isHidden = true
        }
        let sheetNav = try #require(
            sheetWindow.rootViewController.flatMap { findNavigationController(in: $0) },
            "Standalone WorkspaceScopeSwitcherView should host a UINavigationController"
        )
        #expect(sheetNav.isNavigationBarHidden == false)
    }
}
#endif
