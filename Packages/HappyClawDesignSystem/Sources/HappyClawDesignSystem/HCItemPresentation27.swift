import SwiftUI

private extension Optional {
    var hcIsPresent: Bool {
        get { self != nil }
        set {
            if !newValue {
                self = nil
            }
        }
    }
}

/// Availability-gated SDK 27.0 presentation and toolbar helpers for single-source optional item
/// dialogs/alerts, navigation-bar minimization on scroll, and status-bar visibility.
public enum HCItemPresentation27 {
    /// Projects an optional item binding into a boolean presentation binding for pre-27 fallbacks.
    ///
    /// Reading yields `true` while `item.wrappedValue != nil`. Writing `false` clears
    /// `item.wrappedValue` to `nil`, while writing `true` leaves the current item intact.
    public static func isPresentedBinding<Item>(for item: Binding<Item?>) -> Binding<Bool> {
        item.hcIsPresent
    }
}

private enum HCPresentationTitle {
    case key(LocalizedStringKey)
    case string(String)
}

private struct HCConfirmationDialogItemModifier<Item, Actions: View, Message: View>: ViewModifier {
    let title: HCPresentationTitle
    @Binding var item: Item?
    let titleVisibility: Visibility
    let actions: (Item) -> Actions
    let message: (Item) -> Message

    func body(content: Content) -> some View {
        #if compiler(>=6.4)
        if #available(iOS 27.0, macOS 27.0, *) {
            switch title {
            case .key(let titleKey):
                content.confirmationDialog(
                    titleKey,
                    item: $item,
                    titleVisibility: titleVisibility,
                    actions: actions,
                    message: message
                )
            case .string(let titleString):
                content.confirmationDialog(
                    titleString,
                    item: $item,
                    titleVisibility: titleVisibility,
                    actions: actions,
                    message: message
                )
            }
        } else {
            fallbackBody(content: content)
        }
        #else
        fallbackBody(content: content)
        #endif
    }

    @ViewBuilder
    private func fallbackBody(content: Content) -> some View {
        let isPresented = HCItemPresentation27.isPresentedBinding(for: $item)
        switch title {
        case .key(let titleKey):
            content.confirmationDialog(
                titleKey,
                isPresented: isPresented,
                titleVisibility: titleVisibility,
                presenting: item,
                actions: actions,
                message: message
            )
        case .string(let titleString):
            content.confirmationDialog(
                titleString,
                isPresented: isPresented,
                titleVisibility: titleVisibility,
                presenting: item,
                actions: actions,
                message: message
            )
        }
    }
}

private struct HCConfirmationDialogItemNoMessageModifier<Item, Actions: View>: ViewModifier {
    let title: HCPresentationTitle
    @Binding var item: Item?
    let titleVisibility: Visibility
    let actions: (Item) -> Actions

    func body(content: Content) -> some View {
        #if compiler(>=6.4)
        if #available(iOS 27.0, macOS 27.0, *) {
            switch title {
            case .key(let titleKey):
                content.confirmationDialog(
                    titleKey,
                    item: $item,
                    titleVisibility: titleVisibility,
                    actions: actions
                )
            case .string(let titleString):
                content.confirmationDialog(
                    titleString,
                    item: $item,
                    titleVisibility: titleVisibility,
                    actions: actions
                )
            }
        } else {
            fallbackBody(content: content)
        }
        #else
        fallbackBody(content: content)
        #endif
    }

    @ViewBuilder
    private func fallbackBody(content: Content) -> some View {
        let isPresented = HCItemPresentation27.isPresentedBinding(for: $item)
        switch title {
        case .key(let titleKey):
            content.confirmationDialog(
                titleKey,
                isPresented: isPresented,
                titleVisibility: titleVisibility,
                presenting: item,
                actions: actions
            )
        case .string(let titleString):
            content.confirmationDialog(
                titleString,
                isPresented: isPresented,
                titleVisibility: titleVisibility,
                presenting: item,
                actions: actions
            )
        }
    }
}

private struct HCAlertItemModifier<Item, Actions: View, Message: View>: ViewModifier {
    let title: HCPresentationTitle
    @Binding var item: Item?
    let actions: (Item) -> Actions
    let message: (Item) -> Message

    func body(content: Content) -> some View {
        #if compiler(>=6.4)
        if #available(iOS 27.0, macOS 27.0, *) {
            switch title {
            case .key(let titleKey):
                content.alert(
                    titleKey,
                    item: $item,
                    actions: actions,
                    message: message
                )
            case .string(let titleString):
                content.alert(
                    titleString,
                    item: $item,
                    actions: actions,
                    message: message
                )
            }
        } else {
            fallbackBody(content: content)
        }
        #else
        fallbackBody(content: content)
        #endif
    }

    @ViewBuilder
    private func fallbackBody(content: Content) -> some View {
        let isPresented = HCItemPresentation27.isPresentedBinding(for: $item)
        switch title {
        case .key(let titleKey):
            content.alert(
                titleKey,
                isPresented: isPresented,
                presenting: item,
                actions: actions,
                message: message
            )
        case .string(let titleString):
            content.alert(
                titleString,
                isPresented: isPresented,
                presenting: item,
                actions: actions,
                message: message
            )
        }
    }
}

private struct HCAlertItemNoMessageModifier<Item, Actions: View>: ViewModifier {
    let title: HCPresentationTitle
    @Binding var item: Item?
    let actions: (Item) -> Actions

    func body(content: Content) -> some View {
        #if compiler(>=6.4)
        if #available(iOS 27.0, macOS 27.0, *) {
            switch title {
            case .key(let titleKey):
                content.alert(
                    titleKey,
                    item: $item,
                    actions: actions
                )
            case .string(let titleString):
                content.alert(
                    titleString,
                    item: $item,
                    actions: actions
                )
            }
        } else {
            fallbackBody(content: content)
        }
        #else
        fallbackBody(content: content)
        #endif
    }

    @ViewBuilder
    private func fallbackBody(content: Content) -> some View {
        let isPresented = HCItemPresentation27.isPresentedBinding(for: $item)
        switch title {
        case .key(let titleKey):
            content.alert(
                titleKey,
                isPresented: isPresented,
                presenting: item,
                actions: actions
            )
        case .string(let titleString):
            content.alert(
                titleString,
                isPresented: isPresented,
                presenting: item,
                actions: actions
            )
        }
    }
}

/// Explicit iOS 27+ navigation-bar scroll minimization policy.
/// Regular-width detail screens (iPad / unfolded Duo) pass `.never` so the top title capsule
/// never collapses onto scrolling messages; compact non-floating screens may pass `.onScrollDown`.
public enum HCToolbarMinimizationPolicy: Equatable, Sendable {
    case automatic
    case onScrollDown
    case never
}

/// Applies an explicit iOS 27.0+ navigation-bar scroll minimization policy; passes through on
/// earlier iOS versions and non-UIKit platforms.
public struct HCToolbarMinimizationModifier: ViewModifier {
    public let policy: HCToolbarMinimizationPolicy

    public init(policy: HCToolbarMinimizationPolicy) {
        self.policy = policy
    }

    public func body(content: Content) -> some View {
        #if compiler(>=6.4) && canImport(UIKit)
        if #available(iOS 27.0, *) {
            switch policy {
            case .automatic:
                content.toolbarMinimizationBehavior(.automatic, for: .navigationBar)
            case .onScrollDown:
                content.toolbarMinimizationBehavior(.onScrollDown, for: .navigationBar)
            case .never:
                content.toolbarMinimizationBehavior(.never, for: .navigationBar)
            }
        } else {
            content
        }
        #else
        content
        #endif
    }
}

/// Minimizes the iOS navigation bar while scrolling down on iOS 27.0+; passes through on
/// earlier iOS versions and non-UIKit platforms.
public struct HCToolbarMinimizeOnScrollDownModifier: ViewModifier {
    public init() {}

    public func body(content: Content) -> some View {
        content.modifier(HCToolbarMinimizationModifier(policy: .onScrollDown))
    }
}

/// Controls status-bar visibility via `.toolbarVisibility(_:for: .statusBar)` on iOS 27.0+,
/// falling back to `.statusBarHidden(_:)` on earlier iOS versions and passing through on macOS.
public struct HCStatusBarHiddenModifier: ViewModifier {
    public let hidden: Bool

    public init(hidden: Bool) {
        self.hidden = hidden
    }

    public func body(content: Content) -> some View {
        #if canImport(UIKit)
        #if compiler(>=6.4)
        if #available(iOS 27.0, *) {
            content.toolbarVisibility(hidden ? .hidden : .automatic, for: .statusBar)
        } else {
            content.statusBarHidden(hidden)
        }
        #else
        content.statusBarHidden(hidden)
        #endif
        #else
        content
        #endif
    }
}

public extension View {
    /// Presents a confirmation dialog driven by a single optional item binding.
    func hcConfirmationDialog<Item, Actions: View, Message: View>(
        _ titleKey: LocalizedStringKey,
        item: Binding<Item?>,
        titleVisibility: Visibility = .automatic,
        @ViewBuilder actions: @escaping (Item) -> Actions,
        @ViewBuilder message: @escaping (Item) -> Message
    ) -> some View {
        modifier(
            HCConfirmationDialogItemModifier(
                title: .key(titleKey),
                item: item,
                titleVisibility: titleVisibility,
                actions: actions,
                message: message
            )
        )
    }

    /// Presents a confirmation dialog with a string title driven by a single optional item binding.
    @_disfavoredOverload
    func hcConfirmationDialog<S: StringProtocol, Item, Actions: View, Message: View>(
        _ title: S,
        item: Binding<Item?>,
        titleVisibility: Visibility = .automatic,
        @ViewBuilder actions: @escaping (Item) -> Actions,
        @ViewBuilder message: @escaping (Item) -> Message
    ) -> some View {
        modifier(
            HCConfirmationDialogItemModifier(
                title: .string(String(title)),
                item: item,
                titleVisibility: titleVisibility,
                actions: actions,
                message: message
            )
        )
    }

    /// Presents a confirmation dialog without a message driven by a single optional item binding.
    func hcConfirmationDialog<Item, Actions: View>(
        _ titleKey: LocalizedStringKey,
        item: Binding<Item?>,
        titleVisibility: Visibility = .automatic,
        @ViewBuilder actions: @escaping (Item) -> Actions
    ) -> some View {
        modifier(
            HCConfirmationDialogItemNoMessageModifier(
                title: .key(titleKey),
                item: item,
                titleVisibility: titleVisibility,
                actions: actions
            )
        )
    }

    /// Presents a confirmation dialog with a string title and no message driven by a single optional item binding.
    @_disfavoredOverload
    func hcConfirmationDialog<S: StringProtocol, Item, Actions: View>(
        _ title: S,
        item: Binding<Item?>,
        titleVisibility: Visibility = .automatic,
        @ViewBuilder actions: @escaping (Item) -> Actions
    ) -> some View {
        modifier(
            HCConfirmationDialogItemNoMessageModifier(
                title: .string(String(title)),
                item: item,
                titleVisibility: titleVisibility,
                actions: actions
            )
        )
    }

    /// Presents an alert driven by a single optional item binding.
    func hcAlert<Item, Actions: View, Message: View>(
        _ titleKey: LocalizedStringKey,
        item: Binding<Item?>,
        @ViewBuilder actions: @escaping (Item) -> Actions,
        @ViewBuilder message: @escaping (Item) -> Message
    ) -> some View {
        modifier(
            HCAlertItemModifier(
                title: .key(titleKey),
                item: item,
                actions: actions,
                message: message
            )
        )
    }

    /// Presents an alert with a string title driven by a single optional item binding.
    @_disfavoredOverload
    func hcAlert<S: StringProtocol, Item, Actions: View, Message: View>(
        _ title: S,
        item: Binding<Item?>,
        @ViewBuilder actions: @escaping (Item) -> Actions,
        @ViewBuilder message: @escaping (Item) -> Message
    ) -> some View {
        modifier(
            HCAlertItemModifier(
                title: .string(String(title)),
                item: item,
                actions: actions,
                message: message
            )
        )
    }

    /// Presents an alert without a message driven by a single optional item binding.
    func hcAlert<Item, Actions: View>(
        _ titleKey: LocalizedStringKey,
        item: Binding<Item?>,
        @ViewBuilder actions: @escaping (Item) -> Actions
    ) -> some View {
        modifier(
            HCAlertItemNoMessageModifier(
                title: .key(titleKey),
                item: item,
                actions: actions
            )
        )
    }

    /// Presents an alert with a string title and no message driven by a single optional item binding.
    @_disfavoredOverload
    func hcAlert<S: StringProtocol, Item, Actions: View>(
        _ title: S,
        item: Binding<Item?>,
        @ViewBuilder actions: @escaping (Item) -> Actions
    ) -> some View {
        modifier(
            HCAlertItemNoMessageModifier(
                title: .string(String(title)),
                item: item,
                actions: actions
            )
        )
    }

    /// Configures iOS 27.0+ navigation-bar scroll minimization behavior; no-op on older OS versions and macOS.
    func hcToolbarMinimizationBehavior(_ policy: HCToolbarMinimizationPolicy) -> some View {
        modifier(HCToolbarMinimizationModifier(policy: policy))
    }

    /// Minimizes the navigation bar on downward scroll on iOS 27.0+; no-op on older OS versions and macOS.
    func hcToolbarMinimizeOnScrollDown() -> some View {
        modifier(HCToolbarMinimizeOnScrollDownModifier())
    }

    /// Hides or restores the iOS status bar using SDK 27's `.toolbarVisibility(_:for: .statusBar)` when available.
    func hcStatusBarHidden(_ hidden: Bool) -> some View {
        modifier(HCStatusBarHiddenModifier(hidden: hidden))
    }
}
