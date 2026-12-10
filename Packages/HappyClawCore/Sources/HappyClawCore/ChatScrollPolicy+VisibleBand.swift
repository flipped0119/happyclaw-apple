import CoreGraphics

extension HCChatScrollPolicy {
    /// Grid (pt) the viewport band reported to the visible-row tracker is snapped to (RFC-0003 P0-4).
    /// A 120Hz drag would otherwise fire the geometry action every frame for sub-point moves.
    /// Kept well under `followReArmThreshold` (snapping error is at most half a quantum per edge).
    public static let visibleBandQuantum: CGFloat = 4

    /// Snaps a viewport-band coordinate to `visibleBandQuantum`.
    public static func quantizedBandValue(_ value: CGFloat) -> Int {
        guard value.isFinite, abs(value) < 1e12 else { return 0 }
        return Int((value / visibleBandQuantum).rounded()) * Int(visibleBandQuantum)
    }
}
