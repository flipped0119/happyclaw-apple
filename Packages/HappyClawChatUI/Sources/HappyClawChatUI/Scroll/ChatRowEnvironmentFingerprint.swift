import HappyClawDesignSystem
import SwiftUI

/// The environment values that change how hosted chat rows look. Both native list engines (the
/// Mac table and the iOS collection view) host SwiftUI rows outside the page's view tree; when
/// any of these values changes they re-render (and re-measure) every row, other environment
/// changes reach only rows that change anyway.
public struct ChatRowEnvironmentFingerprint: Equatable {
    public var palette: HappyClawPalette
    public var colorScheme: ColorScheme
    public var colorSchemeContrast: ColorSchemeContrast
    public var dynamicTypeSize: DynamicTypeSize
    public var reduceMotion: Bool
    public var legibilityWeight: LegibilityWeight?
    public var layoutDirection: LayoutDirection

    public init(_ environment: EnvironmentValues) {
        palette = environment.hcPalette
        colorScheme = environment.colorScheme
        colorSchemeContrast = environment.colorSchemeContrast
        dynamicTypeSize = environment.dynamicTypeSize
        reduceMotion = environment.accessibilityReduceMotion
        legibilityWeight = environment.legibilityWeight
        layoutDirection = environment.layoutDirection
    }
}
