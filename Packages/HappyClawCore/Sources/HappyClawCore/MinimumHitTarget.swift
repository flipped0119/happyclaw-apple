import Foundation

public enum HCMinimumHitTarget {
    /// Expands around the visual center without participating in layout.
    public static func rect(for bounds: CGRect, minimum: CGFloat = 44) -> CGRect {
        let width = max(bounds.width, minimum)
        let height = max(bounds.height, minimum)
        return CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
    }
}
