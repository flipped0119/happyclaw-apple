import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
#if canImport(UIKit)
import QuartzCore
import UIKit
#endif

/// Atomic resolution of root shell polarity (`usesSectionShell`) and `ShellLayoutMetrics` from the
/// same `(size, isRegularWidthTrait)` sample so size-first or trait-first foldable updates can never
/// mount `UnifiedRegularSplitShell` with stale `protectsInspectorSpace` or `.compact` posture (FLP-553).
struct HCShellLayoutResolution: Equatable, Sendable {
    let usesSectionShell: Bool
    let layoutMetrics: ShellLayoutMetrics

    static func resolve(
        size: CGSize,
        isRegularWidthTrait: Bool,
        isiPadOnMac: Bool,
        previousMetrics: ShellLayoutMetrics?
    ) -> Self {
        let usesSection = HCShellChromePolicy.usesSectionShell(
            isRegularWidth: isRegularWidthTrait,
            containerWidth: size.width
        )
        let metrics = ShellLayoutMetrics.resolve(
            size: size,
            isRegularWidth: usesSection,
            isiPadOnMac: isiPadOnMac,
            previous: previousMetrics
        )
        return Self(usesSectionShell: usesSection, layoutMetrics: metrics)
    }
}

/// Pure, unit-testable policy governing cross-shell posture transitions between unfolded regular
/// (`UnifiedRegularSplitShell`, e.g. iPhone Duo portrait `669×951`) and folded compact (`TabView`,
/// e.g. iPhone Duo outer display `466×678`) (FLP-553).
enum HCShellPostureTransitionPolicy: Equatable, Sendable {
    static let duration: TimeInterval = 0.28
    static let springMass: CGFloat = 1.0
    static let springStiffness: CGFloat = 300
    static let springDamping: CGFloat = 34
    static let foldOverlayEndScale: CGFloat = 0.96
    static let unfoldOverlayEndScale: CGFloat = 1.03

    enum Direction: Equatable, Sendable {
        case regularToCompact
        case compactToRegular
    }

    struct Plan: Equatable, Sendable {
        let direction: Direction
        let animatesSnapshot: Bool
        let preservesActiveChat: Bool
        let resetsInspector: Bool
    }

    static func overlayEndScale(for direction: Direction) -> CGFloat {
        switch direction {
        case .regularToCompact:
            foldOverlayEndScale
        case .compactToRegular:
            unfoldOverlayEndScale
        }
    }

    /// Resolves a cross-shell transition plan when switching between measured regular and compact shells.
    /// Returns `nil` on initial cold-launch measurement (`hasMeasuredPreviousShell == false`) or when
    /// shell polarity did not change, so cold launch never snapshots a blank canvas or hijacks the
    /// compact conversation list default (`FLP-533`).
    static func transitionPlan(
        hasMeasuredPreviousShell: Bool,
        wasRegular: Bool,
        nowRegular: Bool,
        reduceMotion: Bool,
        activeTab: AppTab,
        settingsSheetPresented: Bool,
        chatInboxPresented: Bool,
        hasActiveSession: Bool,
        inspectorPresented: Bool
    ) -> Plan? {
        guard hasMeasuredPreviousShell, wasRegular != nowRegular else { return nil }
        let direction: Direction = wasRegular ? .regularToCompact : .compactToRegular
        let preservesActiveChat = HCCompactLaunchRoutePolicy.shouldPreserveActiveChatOnRegularToCompactFold(
            wasRegular: wasRegular,
            nowRegular: nowRegular,
            activeTab: activeTab,
            settingsSheetPresented: settingsSheetPresented,
            chatInboxPresented: chatInboxPresented,
            hasActiveSession: hasActiveSession
        )
        return Plan(
            direction: direction,
            animatesSnapshot: !reduceMotion,
            preservesActiveChat: preservesActiveChat,
            resetsInspector: inspectorPresented
        )
    }
}

#if canImport(UIKit)
/// Window-scoped UIKit snapshot crossfade coordinator for `UnifiedRegularSplitShell` ⇄ `TabView`
/// transitions (notably iPhone Duo unfolded portrait `669×951` ⇄ folded outer `466×678`).
///
/// Captures the outgoing GPU framebuffer via `window.snapshotView(afterScreenUpdates: false)` right
/// before SwiftUI commits the replacement shell and animates ONLY the disposable overlay snapshot's
/// presentation layer (`opacity` + `CASpringAnimation` scale) — never writing `view.transform` onto
/// any live shell view so `bounds` and safe areas remain completely unpolluted (Alma postmortem/315).
@MainActor
final class HCShellPostureTransitionCoordinator {
    weak var anchorView: UIView?
    private weak var activeSnapshotView: UIView?
    private var transitionGeneration: UInt64 = 0
    private(set) var triggeredTransitionCount: Int = 0
    private(set) var lastTriggeredDirection: HCShellPostureTransitionPolicy.Direction?
    /// Injectable snapshot provider so unit tests can deterministically exercise overlay replacement
    /// and cleanup even on offscreen simulator windows without an active GPU render surface.
    var snapshotProvider: @MainActor (UIWindow) -> UIView? = { window in
        window.snapshotView(afterScreenUpdates: false)
    }
    var transitionDuration: TimeInterval = HCShellPostureTransitionPolicy.duration

    var hasActiveSnapshot: Bool {
        activeSnapshotView?.superview != nil
    }

    init() {}

    @discardableResult
    func beginTransition(
        direction: HCShellPostureTransitionPolicy.Direction,
        reduceMotion: Bool = UIAccessibility.isReduceMotionEnabled
    ) -> Bool {
        cancelActiveTransition()
        guard !reduceMotion,
              let window = anchorView?.window,
              window.bounds.width.isFinite,
              window.bounds.height.isFinite,
              window.bounds.width > 0,
              window.bounds.height > 0,
              let snapshot = snapshotProvider(window) else {
            return false
        }

        snapshot.frame = window.bounds
        snapshot.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        snapshot.isUserInteractionEnabled = false
        snapshot.accessibilityElementsHidden = true
        snapshot.clipsToBounds = true
        window.addSubview(snapshot)

        activeSnapshotView = snapshot
        transitionGeneration &+= 1
        let generation = transitionGeneration
        triggeredTransitionCount += 1
        lastTriggeredDirection = direction

        let endScale = HCShellPostureTransitionPolicy.overlayEndScale(for: direction)
        let duration = max(0.001, transitionDuration)

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, weak snapshot] in
            Task { @MainActor [weak self, weak snapshot] in
                self?.finishTransition(generation: generation, snapshot: snapshot)
            }
        }

        snapshot.layer.opacity = 0
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = Float(1.0)
        fade.toValue = Float(0.0)
        fade.duration = duration
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        snapshot.layer.add(fade, forKey: "hcShellPostureFade")

        let scale = CASpringAnimation(keyPath: "transform")
        scale.fromValue = CATransform3DIdentity
        scale.toValue = CATransform3DMakeScale(endScale, endScale, 1.0)
        scale.mass = HCShellPostureTransitionPolicy.springMass
        scale.stiffness = HCShellPostureTransitionPolicy.springStiffness
        scale.damping = HCShellPostureTransitionPolicy.springDamping
        scale.initialVelocity = 0
        scale.duration = duration
        scale.fillMode = .forwards
        scale.isRemovedOnCompletion = false
        snapshot.layer.add(scale, forKey: "hcShellPostureScale")

        CATransaction.commit()

        // Safety net: if CoreAnimation drops the transaction callback (e.g. app backgrounds mid-fold),
        // generation-fenced cleanup guarantees no ghost snapshot ever remains over the window.
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.05) { [weak self, weak snapshot] in
            self?.finishTransition(generation: generation, snapshot: snapshot)
        }
        return true
    }

    private func finishTransition(generation: UInt64, snapshot: UIView?) {
        if transitionGeneration == generation {
            activeSnapshotView = nil
        }
        snapshot?.layer.removeAllAnimations()
        snapshot?.removeFromSuperview()
    }

    func cancelActiveTransition() {
        transitionGeneration &+= 1
        activeSnapshotView?.layer.removeAllAnimations()
        activeSnapshotView?.removeFromSuperview()
        activeSnapshotView = nil
    }
}

/// Zero-size non-interactive UIKit anchor binding `HCShellPostureTransitionCoordinator` to the local
/// scene `UIWindow` without touching global `UIApplication.shared` or `UIScreen.main`.
struct HCShellPostureTransitionAnchor: UIViewRepresentable {
    let coordinator: HCShellPostureTransitionCoordinator

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.isHidden = true
        view.isUserInteractionEnabled = false
        coordinator.anchorView = view
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        if coordinator.anchorView !== uiView {
            coordinator.anchorView = uiView
        }
    }
}
#endif
