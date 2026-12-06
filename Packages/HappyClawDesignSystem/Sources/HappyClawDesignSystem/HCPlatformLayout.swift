import SwiftUI

// MARK: - iOS 27.1 iPhone Duo Vertical Toolbar Edge Detection (Adapted from Persona ShellSideRail.swift)

public extension EnvironmentValues {
    /// Non-nil when iOS 27.1+ relocates system bars into a vertical side column
    /// (iPhone Duo 5.4" outer display or unfolded landscape pose).
    @Entry var hcToolbarVerticalEdge: HorizontalEdge? = nil
}

private struct HCVerticalToolbarEdgeReader: ViewModifier {
    @Binding var edge: HorizontalEdge?

    func body(content: Content) -> some View {
        #if compiler(>=6.4) && os(iOS)
        if #available(iOS 27.1, *) {
            content.modifier(HCSystemVerticalToolbarEdgeObserver(edge: $edge))
        } else {
            content
        }
        #else
        content
        #endif
    }
}

#if compiler(>=6.4) && os(iOS)
@available(iOS 27.1, *)
private struct HCSystemVerticalToolbarEdgeObserver: ViewModifier {
    @Environment(\.toolbarVerticalEdge) private var systemEdge
    @Binding var edge: HorizontalEdge?

    func body(content: Content) -> some View {
        content
            .onChange(of: systemEdge, initial: true) { _, next in
                if edge != next {
                    edge = next
                }
            }
    }
}
#endif

// MARK: - Cross-Platform Adaptive Form, List, and Sheet Sizing Modifiers (iOS 26/27 + iPhone Duo + macOS 26 Tahoe)

public struct HCAdaptiveSheetFrameModifier: ViewModifier {
    let minWidth: CGFloat
    let idealWidth: CGFloat
    let minHeight: CGFloat
    let idealHeight: CGFloat

    public init(minWidth: CGFloat, idealWidth: CGFloat, minHeight: CGFloat, idealHeight: CGFloat) {
        self.minWidth = minWidth
        self.idealWidth = idealWidth
        self.minHeight = minHeight
        self.idealHeight = idealHeight
    }

    public func body(content: Content) -> some View {
        #if os(macOS)
        content
            .frame(minWidth: minWidth, idealWidth: idealWidth, minHeight: minHeight, idealHeight: idealHeight)
        #else
        content
        #endif
    }
}

public extension View {
    /// Observes iOS 27.1+ vertical toolbar edge placement (iPhone Duo outer display / landscape).
    func hcReadsVerticalToolbarEdge(_ edge: Binding<HorizontalEdge?>) -> some View {
        modifier(HCVerticalToolbarEdgeReader(edge: edge))
    }

    /// Gives macOS sheets proper desktop dimensions (since macOS ignores iOS `.presentationDetents`).
    func hcAdaptiveSheetFrame(
        minWidth: CGFloat = 460,
        idealWidth: CGFloat = 540,
        minHeight: CGFloat = 420,
        idealHeight: CGFloat = 560
    ) -> some View {
        modifier(
            HCAdaptiveSheetFrameModifier(
                minWidth: minWidth,
                idealWidth: idealWidth,
                minHeight: minHeight,
                idealHeight: idealHeight
            )
        )
    }

    /// Applies Apple-native grouped Form appearance on both macOS 26 Tahoe (`.formStyle(.grouped)`)
    /// and iOS 26/27 (default inset grouped Form).
    @ViewBuilder
    func hcGroupedFormStyle() -> some View {
        #if os(macOS)
        self.formStyle(.grouped)
        #else
        self
        #endif
    }

    /// Applies Apple-native sidebar list style on macOS (`.sidebar`) and `.insetGrouped` on iOS.
    @ViewBuilder
    func hcSidebarListStyle() -> some View {
        #if os(macOS)
        self.listStyle(.sidebar)
        #elseif os(iOS)
        self.listStyle(.insetGrouped)
        #else
        self
        #endif
    }

    /// Applies Apple-native grouped content list style on macOS (`.inset`) and `.insetGrouped` on iOS.
    @ViewBuilder
    func hcGroupedListStyle() -> some View {
        #if os(macOS)
        self.listStyle(.inset)
        #elseif os(iOS)
        self.listStyle(.insetGrouped)
        #else
        self
        #endif
    }
}
