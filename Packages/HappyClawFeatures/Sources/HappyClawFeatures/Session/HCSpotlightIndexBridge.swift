import Foundation

/// Process-local bridge allowing `HappyClawFeatures` security and account-lifecycle boundaries
/// to invalidate CoreSpotlight App Entity entries owned by the iOS / macOS app targets without
/// introducing a reverse module dependency on `AppIntents` or `CoreSpotlight`.
@MainActor
public enum HCSpotlightIndexBridge {
    private static var invalidator: (@MainActor () -> Void)?
    public private(set) static var invalidationGeneration: UInt64 = 0

    /// Registers the host target's Spotlight invalidation callback (wired at app launch).
    public static func registerInvalidator(_ handler: @escaping @MainActor () -> Void) {
        invalidator = handler
    }

    /// Advances the invalidation generation synchronously and requests immediate Spotlight purge.
    public static func invalidateIndex() {
        invalidationGeneration &+= 1
        invalidator?()
    }
}
