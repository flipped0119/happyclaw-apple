import CoreGraphics

/// Row and control heights for the input device: 44pt touch targets on iOS/iPadOS, the denser
/// 28pt rows of native Mac lists (System Settings, Finder sidebars) under a pointer.
public enum HCPointerMetrics {
    #if canImport(AppKit) && !targetEnvironment(macCatalyst)
    public static let listRowMinHeight: CGFloat = 28
    #else
    public static let listRowMinHeight: CGFloat = 44
    #endif
}
