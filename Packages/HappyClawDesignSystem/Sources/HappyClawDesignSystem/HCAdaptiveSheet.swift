import SwiftUI

public enum HCAdaptivePresentationChannel: Equatable, Sendable {
    case none, popover, sheet
}

/// Samples the width preference once per presentation, even across size class changes.
public struct HCAdaptivePresentationLock: Equatable, Sendable {
    public var heldWide: Bool?

    public init(heldWide: Bool? = nil) {
        self.heldWide = heldWide
    }

    public mutating func sync(isPresented: Bool, currentIsWide: Bool) {
        heldWide = isPresented ? (heldWide ?? currentIsWide) : nil
    }

    public func resolvedIsWide(currentIsWide: Bool) -> Bool {
        heldWide ?? currentIsWide
    }

    public func activeChannel(isPresented: Bool, currentIsWide: Bool) -> HCAdaptivePresentationChannel {
        guard isPresented else { return .none }
        return resolvedIsWide(currentIsWide: currentIsWide) ? .popover : .sheet
    }

    /// Keeps top-anchored `.popover` active across iPhone portrait, iPhone Duo outer (`678pt`),
    /// unfolded Duo landscape (`669pt`, `hasVerticalToolbar == true`), iPad, and macOS so top-bar
    /// triggers open naturally downward from their source button; falls back to `.sheet` strictly
    /// on compact-height landscape phones (`isCompactHeight == true`, FLP-533).
    public static func effectivePrefersPopover(
        prefersPopover: Bool,
        isCompactHeight: Bool,
        hasVerticalToolbar: Bool
    ) -> Bool {
        _ = hasVerticalToolbar
        return prefersPopover && !isCompactHeight
    }
}

public struct HCLockedPopoverOrSheetModifier<Presented: View>: ViewModifier {
    @Binding private var isPresented: Bool
    @State private var lock = HCAdaptivePresentationLock()
    @Environment(\.hcToolbarVerticalEdge) private var toolbarVerticalEdge
    #if canImport(UIKit)
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    #endif

    private let prefersPopover: Bool
    private let popoverWidth: CGFloat?
    private let popoverHeight: CGFloat?
    private let popoverBackground: Color?
    private let sheetBackground: Color?
    private let onDismiss: (() -> Void)?
    private let presented: () -> Presented

    public init(
        isPresented: Binding<Bool>,
        prefersPopover: Bool,
        popoverWidth: CGFloat? = nil,
        popoverHeight: CGFloat? = nil,
        popoverBackground: Color? = nil,
        sheetBackground: Color? = nil,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping () -> Presented
    ) {
        _isPresented = isPresented
        self.prefersPopover = prefersPopover
        self.popoverWidth = popoverWidth
        self.popoverHeight = popoverHeight
        self.popoverBackground = popoverBackground
        self.sheetBackground = sheetBackground ?? popoverBackground
        self.onDismiss = onDismiss
        presented = content
    }

    private var effectivePrefersPopover: Bool {
        #if canImport(UIKit)
        let isCompactHeight = verticalSizeClass == .compact
        #else
        let isCompactHeight = false
        #endif
        return HCAdaptivePresentationLock.effectivePrefersPopover(
            prefersPopover: prefersPopover,
            isCompactHeight: isCompactHeight,
            hasVerticalToolbar: toolbarVerticalEdge != nil
        )
    }

    public func body(content: Content) -> some View {
        content
            .popover(isPresented: binding(for: .popover), arrowEdge: .top) {
                presented()
                    .frame(width: popoverWidth)
                    .frame(idealHeight: popoverHeight, maxHeight: popoverHeight)
                    .presentationCompactAdaptation(.popover)
                    .hcOptionalPresentationBackground(popoverBackground)
            }
            .sheet(isPresented: binding(for: .sheet), onDismiss: onDismiss) {
                presented()
                    #if canImport(UIKit)
                    .hcMediumOrLargeSheetDetents()
                    .presentationDragIndicator(.visible)
                    #endif
                    .hcOptionalPresentationBackground(sheetBackground)
            }
            .onChange(of: isPresented, initial: true) { _, presented in
                // Only sheets have a native dismissal callback. Read the old lock before resetting it.
                let closedPopover = !presented && lock.heldWide == true
                lock.sync(isPresented: presented, currentIsWide: effectivePrefersPopover)
                if closedPopover { onDismiss?() }
            }
    }

    private func binding(for channel: HCAdaptivePresentationChannel) -> Binding<Bool> {
        Binding(
            get: {
                lock.activeChannel(isPresented: isPresented, currentIsWide: effectivePrefersPopover) == channel
            },
            set: { value in
                guard isPresented,
                      lock.activeChannel(isPresented: true, currentIsWide: effectivePrefersPopover) == channel else {
                    return
                }
                isPresented = value
            }
        )
    }
}

private extension View {
    func hcOptionalPresentationBackground(_ color: Color?) -> some View {
        presentationBackground(
            color.map { AnyShapeStyle($0) } ?? AnyShapeStyle(Material.regularMaterial)
        )
    }
}

public struct HCLargeContentSheetSizingModifier: ViewModifier {
    public init() {}

    public func body(content: Content) -> some View {
        #if canImport(UIKit)
        if #available(iOS 18.0, *) {
            content.presentationSizing(.page)
        } else {
            content.presentationDetents([.large])
        }
        #else
        content
        #endif
    }
}

public struct HCMediumOrLargeSheetDetentsModifier: ViewModifier {
    @Environment(\.hcToolbarVerticalEdge) private var toolbarVerticalEdge
    #if canImport(UIKit)
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    #endif

    public init() {}

    public func body(content: Content) -> some View {
        #if canImport(UIKit)
        let usesFullHeight = HCDuoOuterLayoutPolicy.usesFullHeightSheet(
            hasVerticalToolbar: toolbarVerticalEdge != nil,
            isCompactHeight: verticalSizeClass == .compact
        )
        let detents: Set<PresentationDetent> = usesFullHeight ? [.large] : [.medium, .large]
        content.presentationDetents(detents)
        #else
        content
        #endif
    }
}

public extension View {
    /// Applies `[.medium, .large]` half-screen detents (defaulting to `.medium` and expanding
    /// smoothly to `.large`), falling back to `[.large]` only on compact-height landscape phones (FLP-533).
    func hcMediumOrLargeSheetDetents() -> some View {
        modifier(HCMediumOrLargeSheetDetentsModifier())
    }

    /// The sheet inherits the popover background unless a separate color is supplied.
    func hcLockedPopoverOrSheet<Presented: View>(
        isPresented: Binding<Bool>,
        prefersPopover: Bool,
        popoverWidth: CGFloat? = nil,
        popoverHeight: CGFloat? = nil,
        popoverBackground: Color? = nil,
        sheetBackground: Color? = nil,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping () -> Presented
    ) -> some View {
        modifier(HCLockedPopoverOrSheetModifier(
            isPresented: isPresented,
            prefersPopover: prefersPopover,
            popoverWidth: popoverWidth,
            popoverHeight: popoverHeight,
            popoverBackground: popoverBackground,
            sheetBackground: sheetBackground,
            onDismiss: onDismiss,
            content: content
        ))
    }

    func hcLargeContentSheetSizing() -> some View {
        modifier(HCLargeContentSheetSizingModifier())
    }
}
