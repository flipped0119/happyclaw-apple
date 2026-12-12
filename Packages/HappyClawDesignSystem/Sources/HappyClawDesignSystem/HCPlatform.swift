import Foundation

#if os(iOS)
import UIKit

/// Platform facts for design-system code, so call sites branch at runtime instead of adding
/// `#if os(` directives (ARCHITECTURE.md §5 keeps their count from growing).
public enum HCPlatform {
    /// True on macOS, which has no Dynamic Type.
    public static let isMac = false
    /// True on iPhone (not iPad).
    @MainActor public static var isPhone: Bool { UIDevice.current.userInterfaceIdiom == .phone }
}
#else
public enum HCPlatform {
    public static let isMac = true
    @MainActor public static var isPhone: Bool { false }
}
#endif
