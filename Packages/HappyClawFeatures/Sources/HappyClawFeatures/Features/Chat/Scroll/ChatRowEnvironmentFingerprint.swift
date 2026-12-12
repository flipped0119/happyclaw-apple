import HappyClawDesignSystem
import SwiftUI

/// The environment values that change how hosted chat rows look. Both native list engines (the
/// Mac table and the iOS collection view) host SwiftUI rows outside the page's view tree; when
/// any of these values changes they re-render (and re-measure) every row, other environment
/// changes reach only rows that change anyway.
struct ChatRowEnvironmentFingerprint: Equatable {
    var palette: HappyClawPalette
    var colorScheme: ColorScheme
    var colorSchemeContrast: ColorSchemeContrast
    var dynamicTypeSize: DynamicTypeSize
    var reduceMotion: Bool
    var legibilityWeight: LegibilityWeight?
    var layoutDirection: LayoutDirection

    init(_ environment: EnvironmentValues) {
        palette = environment.hcPalette
        colorScheme = environment.colorScheme
        colorSchemeContrast = environment.colorSchemeContrast
        dynamicTypeSize = environment.dynamicTypeSize
        reduceMotion = environment.accessibilityReduceMotion
        legibilityWeight = environment.legibilityWeight
        layoutDirection = environment.layoutDirection
    }
}
