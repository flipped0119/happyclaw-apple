import Foundation

/// Platform facts for design-system code, so call sites branch at runtime instead of adding
/// `#if os(` directives (ARCHITECTURE.md §5 keeps their count from growing).
public enum HCPlatform {
    /// True on macOS, which has no Dynamic Type.
    #if canImport(AppKit) && !targetEnvironment(macCatalyst)
    public static let isMac = true
    #else
    public static let isMac = false
    #endif
}
