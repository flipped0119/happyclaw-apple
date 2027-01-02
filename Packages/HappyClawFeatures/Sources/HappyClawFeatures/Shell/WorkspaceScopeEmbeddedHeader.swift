import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
#if canImport(UIKit)
import UIKit
#endif

/// Pure decision rules for keeping `UINavigationController.interactivePopGestureRecognizer` alive
/// when both the root sidebar and pushed destination hide the system navigation bar (FLP-561).
enum HCInteractivePopGesturePolicy {
    static func shouldBeginInteractivePop(
        viewControllerCount: Int,
        hasTransitionCoordinator: Bool,
        hasPresentedViewController: Bool
    ) -> Bool {
        viewControllerCount > 1 && !hasTransitionCoordinator && !hasPresentedViewController
    }

    static func shouldBeginContentInteractivePop(
        viewControllerCount: Int,
        hasTransitionCoordinator: Bool,
        hasPresentedViewController: Bool,
        velocityX: CGFloat,
        velocityY: CGFloat,
        isRightToLeft: Bool
    ) -> Bool {
        guard shouldBeginInteractivePop(
            viewControllerCount: viewControllerCount,
            hasTransitionCoordinator: hasTransitionCoordinator,
            hasPresentedViewController: hasPresentedViewController
        ) else {
            return false
        }
        let logicalVx = isRightToLeft ? -velocityX : velocityX
        return logicalVx > 0 && abs(logicalVx) > abs(velocityY) * 1.25
    }
}

/// Inline top header and glass search bar pinned via `.safeAreaInset(edge: .top, spacing: 0)` when
/// `WorkspaceScopeSwitcherView` is pushed inside the floating Liquid Glass sidebar drawer (FLP-561).
///
/// Shares `HCSidebarHeaderMetrics` with `SidebarMinimalHeaderRow` so the pushed `< 工作区 +` bar
/// sits at the exact same vertical baseline as the root `[ ◧ 对话 > ⚟ ]` header with zero
/// navigation-bar show/hide jump during push and pop transitions.
struct WorkspaceScopeInlineHeaderAndSearch: View {
    @Environment(\.hcPalette) private var palette
    @FocusState private var isSearchFocused: Bool

    let title: String
    let newWorkspaceSymbolName: String
    @Binding var query: String
    let onBack: () -> Void
    let onNewWorkspace: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HCGlassEffectGroup(spacing: HCSidebarHeaderMetrics.itemSpacing) {
                HStack(alignment: .center, spacing: HCSidebarHeaderMetrics.itemSpacing) {
                    Button {
                        HCHaptics.light()
                        onBack()
                    } label: {
                        Image(systemName: "chevron.backward")
                            .hcScaledFont(size: 16, weight: .semibold)
                            .foregroundStyle(palette.textPrimary)
                            .frame(width: 24, height: 24)
                    }
                    .hcNativeGlassButtonStyle(prominent: false, shape: .circle)
                    .frame(
                        minWidth: HCSidebarHeaderMetrics.controlTargetSize,
                        minHeight: HCSidebarHeaderMetrics.controlTargetSize
                    )
                    .contentShape(Rectangle())
                    .accessibilityLabel("返回")
                    .accessibilityIdentifier("chat-list-scope-back")

                    Spacer(minLength: 4)

                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(minHeight: HCSidebarHeaderMetrics.controlTargetSize)
                        .accessibilityAddTraits(.isHeader)

                    Spacer(minLength: 4)

                    Button {
                        onNewWorkspace()
                    } label: {
                        Image(systemName: newWorkspaceSymbolName)
                            .hcScaledFont(size: 16, weight: .semibold)
                            .foregroundStyle(palette.textPrimary)
                            .frame(width: 24, height: 24)
                    }
                    .hcNativeGlassButtonStyle(prominent: false, shape: .circle)
                    .frame(
                        minWidth: HCSidebarHeaderMetrics.controlTargetSize,
                        minHeight: HCSidebarHeaderMetrics.controlTargetSize
                    )
                    .contentShape(Rectangle())
                    .accessibilityLabel("新建工作区")
                    .accessibilityIdentifier("chat-list-scope-new-workspace")
                }
            }
            .padding(.leading, HCSidebarHeaderMetrics.outerLeadingInset)
            .padding(.trailing, HCSidebarHeaderMetrics.outerTrailingInset)
            .padding(.top, HCSidebarHeaderMetrics.topPadding)
            .padding(.bottom, HCSidebarHeaderMetrics.bottomPadding)
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(palette.textMuted)
                    .accessibilityHidden(true)
                    .onTapGesture {
                        isSearchFocused = true
                    }

                TextField("搜索工作区", text: $query)
                    .textFieldStyle(.plain)
                    .font(.subheadline)
                    .foregroundStyle(palette.textPrimary)
                    .focused($isSearchFocused)
                    .submitLabel(.search)
                    .frame(maxWidth: .infinity, minHeight: HCSidebarHeaderMetrics.controlTargetSize)
                    .accessibilityIdentifier("chat-list-scope-search-field")

                if !query.isEmpty {
                    Button {
                        HCHaptics.light()
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.footnote)
                            .foregroundStyle(palette.textMuted)
                            .frame(
                                minWidth: HCSidebarHeaderMetrics.controlTargetSize,
                                minHeight: HCSidebarHeaderMetrics.controlTargetSize
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清空搜索")
                    .accessibilityIdentifier("chat-list-scope-search-clear")
                }
            }
            .padding(.leading, 14)
            .padding(.trailing, query.isEmpty ? 14 : 4)
            .frame(minHeight: HCSidebarHeaderMetrics.controlTargetSize)
            .hcLiquidGlass(in: Capsule(), interactive: true)
            .padding(.horizontal, 12)
            .padding(.top, 4)
            .padding(.bottom, 6)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-list-scope-inline-header")
    }
}

#if canImport(UIKit)
/// Lightweight `UIGestureRecognizerDelegate` that keeps left-edge and iOS 26+ content-area
/// interactive pop working on a `UINavigationController` whose navigation bar is hidden (FLP-561).
@MainActor
final class HCNavigationInteractivePopDelegate: NSObject, UIGestureRecognizerDelegate {
    weak var navigationController: UINavigationController?

    init(navigationController: UINavigationController) {
        self.navigationController = navigationController
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let nav = navigationController else { return false }
        #if compiler(>=6.2)
        if #available(iOS 26.0, *), gestureRecognizer === nav.interactiveContentPopGestureRecognizer {
            var node = touch.view
            while let current = node, current !== nav.view {
                if current is UITextField || current is UITextView || current is UISlider {
                    return false
                }
                node = current.superview
            }
        }
        #endif
        return true
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let nav = navigationController else { return false }
        #if compiler(>=6.2)
        if #available(iOS 26.0, *),
           gestureRecognizer === nav.interactiveContentPopGestureRecognizer,
           let pan = gestureRecognizer as? UIPanGestureRecognizer,
           let navView = nav.viewIfLoaded {
            let velocity = pan.velocity(in: navView)
            return HCInteractivePopGesturePolicy.shouldBeginContentInteractivePop(
                viewControllerCount: nav.viewControllers.count,
                hasTransitionCoordinator: nav.transitionCoordinator != nil,
                hasPresentedViewController: nav.presentedViewController != nil,
                velocityX: velocity.x,
                velocityY: velocity.y,
                isRightToLeft: navView.effectiveUserInterfaceLayoutDirection == .rightToLeft
            )
        }
        #endif
        return HCInteractivePopGesturePolicy.shouldBeginInteractivePop(
            viewControllerCount: nav.viewControllers.count,
            hasTransitionCoordinator: nav.transitionCoordinator != nil,
            hasPresentedViewController: nav.presentedViewController != nil
        )
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard let nav = navigationController,
              let navView = nav.viewIfLoaded,
              gestureRecognizer.numberOfTouches > 0,
              otherGestureRecognizer is UIPanGestureRecognizer,
              !(otherGestureRecognizer is UIScreenEdgePanGestureRecognizer),
              let otherView = otherGestureRecognizer.view else {
            return false
        }
        let isPopGesture: Bool
        if gestureRecognizer === nav.interactivePopGestureRecognizer {
            isPopGesture = true
        } else {
            #if compiler(>=6.2)
            if #available(iOS 26.0, *), gestureRecognizer === nav.interactiveContentPopGestureRecognizer {
                isPopGesture = true
            } else {
                isPopGesture = false
            }
            #else
            isPopGesture = false
            #endif
        }
        guard isPopGesture, otherGestureRecognizer !== gestureRecognizer else {
            return false
        }
        return otherView.isDescendant(of: navView)
    }
}

/// Zero-size `.background` leaf that attaches `HCNavigationInteractivePopDelegate` to the enclosing
/// SwiftUI `NavigationStack` `UINavigationController` while a navigation-bar-hidden destination is
/// active, restoring the original delegate cleanly once popped.
struct HCNavigationInteractivePopEnabler: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> HCInteractivePopBridgeViewController {
        HCInteractivePopBridgeViewController()
    }

    func updateUIViewController(_ uiViewController: HCInteractivePopBridgeViewController, context: Context) {
        uiViewController.installIfNeeded()
    }

    static func dismantleUIViewController(_ uiViewController: HCInteractivePopBridgeViewController, coordinator: ()) {
        uiViewController.restoreIfNeeded()
    }
}

@MainActor
final class HCInteractivePopBridgeViewController: UIViewController {
    private weak var attachedNavigationController: UINavigationController?
    private weak var previousEdgeDelegate: (any UIGestureRecognizerDelegate)?
    private weak var previousContentDelegate: (any UIGestureRecognizerDelegate)?
    private var previousEdgeEnabled: Bool?
    private var previousContentEnabled: Bool?
    private var popDelegate: HCNavigationInteractivePopDelegate?

    override func loadView() {
        let placeholder = UIView(frame: .zero)
        placeholder.isHidden = true
        placeholder.isUserInteractionEnabled = false
        view = placeholder
    }

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        if parent == nil {
            restoreIfNeeded()
        } else {
            installIfNeeded()
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        installIfNeeded()
        // Re-apply after SwiftUI's NavigationStack finishes its post-appearance bar update pass.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.parent != nil, !self.isMovingFromParent, !self.isBeingDismissed else { return }
            self.installIfNeeded()
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isMovingFromParent || parent == nil || navigationController == nil {
            restoreIfNeeded()
        }
    }

    func installIfNeeded() {
        guard let nav = navigationController else { return }
        let edgeRecognizer = nav.interactivePopGestureRecognizer
        let contentRecognizer: UIGestureRecognizer?
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            contentRecognizer = nav.interactiveContentPopGestureRecognizer
        } else {
            contentRecognizer = nil
        }
        #else
        contentRecognizer = nil
        #endif

        guard edgeRecognizer != nil || contentRecognizer != nil else { return }

        if attachedNavigationController === nav, let popDelegate {
            if let edgeRecognizer {
                if previousEdgeEnabled == nil {
                    previousEdgeEnabled = edgeRecognizer.isEnabled
                }
                if edgeRecognizer.delegate !== popDelegate {
                    previousEdgeDelegate = edgeRecognizer.delegate
                    edgeRecognizer.delegate = popDelegate
                }
                edgeRecognizer.isEnabled = true
            }
            if let contentRecognizer {
                if previousContentEnabled == nil {
                    previousContentEnabled = contentRecognizer.isEnabled
                }
                if contentRecognizer.delegate !== popDelegate {
                    previousContentDelegate = contentRecognizer.delegate
                    contentRecognizer.delegate = popDelegate
                }
                contentRecognizer.isEnabled = true
            }
            return
        }

        restoreIfNeeded()
        let delegate = HCNavigationInteractivePopDelegate(navigationController: nav)
        attachedNavigationController = nav
        popDelegate = delegate
        if let edgeRecognizer {
            previousEdgeDelegate = edgeRecognizer.delegate
            previousEdgeEnabled = edgeRecognizer.isEnabled
            edgeRecognizer.delegate = delegate
            edgeRecognizer.isEnabled = true
        }
        if let contentRecognizer {
            previousContentDelegate = contentRecognizer.delegate
            previousContentEnabled = contentRecognizer.isEnabled
            contentRecognizer.delegate = delegate
            contentRecognizer.isEnabled = true
        }
    }

    func restoreIfNeeded() {
        if let nav = attachedNavigationController, let popDelegate {
            if let edgeRecognizer = nav.interactivePopGestureRecognizer,
               edgeRecognizer.delegate === popDelegate {
                edgeRecognizer.delegate = previousEdgeDelegate
                if let previousEdgeEnabled {
                    edgeRecognizer.isEnabled = previousEdgeEnabled
                }
            }
            #if compiler(>=6.2)
            if #available(iOS 26.0, *),
               let contentRecognizer = nav.interactiveContentPopGestureRecognizer,
               contentRecognizer.delegate === popDelegate {
                contentRecognizer.delegate = previousContentDelegate
                if let previousContentEnabled {
                    contentRecognizer.isEnabled = previousContentEnabled
                }
            }
            #endif
        }
        attachedNavigationController = nil
        previousEdgeDelegate = nil
        previousContentDelegate = nil
        previousEdgeEnabled = nil
        previousContentEnabled = nil
        popDelegate = nil
    }
}
#endif
