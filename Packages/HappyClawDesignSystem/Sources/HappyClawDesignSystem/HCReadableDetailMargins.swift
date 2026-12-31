import CoreGraphics
import SwiftUI

/// Pure horizontal scroll-content margin policy for regular-width detail forms and lists
/// (Settings Sheet detail, Agents detail, Automations & Work Items list/detail).
///
/// Centers content inside a comfortable `720 pt` readable column while keeping outer scrollbars
/// flush against the far trailing edge (`.contentMargins(.horizontal, ..., for: .scrollContent)`).
/// Calibrates against native `.insetGrouped` system margins so narrow containers never double-stack insets.
public enum HCReadableDetailMarginsPolicy: Equatable, Sendable {
    public static let maxContentWidth: CGFloat = 720
    public static let defaultMinMargin: CGFloat = 20

    /// Computes the horizontal margin `max(minMargin, floor((containerWidth - maxContentWidth) / 2))`.
    public static func horizontalMargin(
        containerWidth: CGFloat,
        maxContentWidth: CGFloat = maxContentWidth,
        minMargin: CGFloat = defaultMinMargin
    ) -> CGFloat {
        guard containerWidth.isFinite, containerWidth > 0,
              maxContentWidth.isFinite, maxContentWidth > 0 else {
            return minMargin
        }
        let centered = floor((containerWidth - maxContentWidth) / 2)
        return max(minMargin, centered)
    }

    /// Returns the explicit `.contentMargins(.horizontal, ..., for: .scrollContent)` value when
    /// regular width exceeds `maxContentWidth + 2 * minMargin`, or `nil` so compact and narrow
    /// grouped `Form`/`List` containers preserve native system insets without double-stacking.
    public static func resolvedContentMargin(
        containerWidth: CGFloat,
        isRegularWidth: Bool,
        maxContentWidth: CGFloat = maxContentWidth,
        minMargin: CGFloat = defaultMinMargin
    ) -> CGFloat? {
        guard isRegularWidth,
              containerWidth.isFinite,
              containerWidth > 0,
              maxContentWidth.isFinite,
              maxContentWidth > 0 else {
            return nil
        }
        let centered = floor((containerWidth - maxContentWidth) / 2)
        guard centered > minMargin else { return nil }
        return centered
    }

    /// Additional symmetric horizontal safe-area padding beyond the system `.insetGrouped`
    /// default margin (`minMargin`), used on UIKit so `List`/`Form` cards center symmetrically
    /// inside `maxContentWidth` while keeping scroll indicators flush against the trailing edge.
    public static func resolvedExtraSafeAreaPadding(
        containerWidth: CGFloat,
        isRegularWidth: Bool,
        maxContentWidth: CGFloat = maxContentWidth,
        minMargin: CGFloat = defaultMinMargin
    ) -> CGFloat {
        guard let margin = resolvedContentMargin(
            containerWidth: containerWidth,
            isRegularWidth: isRegularWidth,
            maxContentWidth: maxContentWidth,
            minMargin: minMargin
        ) else {
            return 0
        }
        return max(0, margin - minMargin)
    }
}

/// Applies `720 pt` centered readable content margins to a `Form` or `List` on wide regular
/// containers while keeping scroll indicators flush against the trailing edge.
public struct HCReadableDetailMarginsModifier: ViewModifier {
    #if canImport(UIKit)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @State private var measuredWidthPoints: Int = 0

    let maxContentWidth: CGFloat
    let minMargin: CGFloat

    public init(
        maxContentWidth: CGFloat = HCReadableDetailMarginsPolicy.maxContentWidth,
        minMargin: CGFloat = HCReadableDetailMarginsPolicy.defaultMinMargin
    ) {
        self.maxContentWidth = maxContentWidth
        self.minMargin = minMargin
    }

    private var isRegularWidth: Bool {
        #if canImport(UIKit)
        horizontalSizeClass == .regular
        #else
        true
        #endif
    }

    public func body(content: Content) -> some View {
        #if canImport(UIKit)
        let extraPadding = HCReadableDetailMarginsPolicy.resolvedExtraSafeAreaPadding(
            containerWidth: CGFloat(measuredWidthPoints),
            isRegularWidth: isRegularWidth,
            maxContentWidth: maxContentWidth,
            minMargin: minMargin
        )
        content
            .safeAreaPadding(.horizontal, extraPadding)
            .contentMargins(.horizontal, 0, for: .scrollIndicators)
            .onGeometryChange(for: Int.self) { proxy in
                let width = proxy.size.width
                guard width.isFinite, width > 0 else { return 0 }
                return Int(width.rounded())
            } action: { next in
                if measuredWidthPoints != next {
                    measuredWidthPoints = next
                }
            }
        #else
        let margin = HCReadableDetailMarginsPolicy.resolvedContentMargin(
            containerWidth: CGFloat(measuredWidthPoints),
            isRegularWidth: isRegularWidth,
            maxContentWidth: maxContentWidth,
            minMargin: minMargin
        )
        content
            .contentMargins(.horizontal, margin, for: .scrollContent)
            .onGeometryChange(for: Int.self) { proxy in
                let width = proxy.size.width
                guard width.isFinite, width > 0 else { return 0 }
                return Int(width.rounded())
            } action: { next in
                if measuredWidthPoints != next {
                    measuredWidthPoints = next
                }
            }
        #endif
    }
}

public extension View {
    /// Centers regular-width `Form` / `List` scroll content inside a `720 pt` readable column while
    /// keeping outer scroll indicators full-bleed along the trailing edge and avoiding double insets.
    func hcReadableDetailMargins(
        maxContentWidth: CGFloat = HCReadableDetailMarginsPolicy.maxContentWidth,
        minMargin: CGFloat = HCReadableDetailMarginsPolicy.defaultMinMargin
    ) -> some View {
        modifier(
            HCReadableDetailMarginsModifier(
                maxContentWidth: maxContentWidth,
                minMargin: minMargin
            )
        )
    }
}
