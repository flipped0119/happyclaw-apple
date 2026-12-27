import SwiftUI

/// Fades conversation content into the page color just above the docked composer, so text
/// dissolves rather than being cut off at the composer edge. Never intercepts touches.
public struct HCFooterFog: View {
    public let color: Color

    public init(color: Color) {
        self.color = color
    }

    public static let height: CGFloat = 28

    /// Smoothstep-eased opacity stops (0 at the top, 1 at the composer edge).
    public static let stops: [Double] = (0...6).map { i in
        let t = Double(i) / 6
        return t * t * (3 - 2 * t)
    }

    public var body: some View {
        LinearGradient(
            stops: Self.stops.enumerated().map { i, alpha in
                .init(color: color.opacity(alpha), location: Double(i) / Double(Self.stops.count - 1))
            },
            startPoint: .top,
            endPoint: .bottom
        )
        .frame(height: Self.height)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
