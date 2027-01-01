#if canImport(UIKit)
import CoreGraphics
import Foundation
import UIKit

extension NSAttributedString.Key {
    /// Inline code pill background fill color drawn behind monospaced code runs in `HCNativeProseUIView`.
    public static let hcInlineCode = NSAttributedString.Key("io.happyclaw.nativeProse.inlineCode")
}

/// Computes and draws subtle rounded pill backgrounds behind `.hcInlineCode` spans in native prose.
@MainActor
public enum HCNativeInlineCodeBackgroundRenderer {
    public struct PillRect: Equatable {
        public let rect: CGRect
        public let color: UIColor

        public init(rect: CGRect, color: UIColor) {
            self.rect = rect
            self.color = color
        }
    }

    public static let horizontalPadding: CGFloat = 2.5
    public static let verticalPadding: CGFloat = 0.5
    public static let cornerRadius: CGFloat = 4

    /// Fast zero-allocation check so paragraphs without inline code skip layout-manager setup completely.
    public static func containsInlineCode(in text: NSAttributedString) -> Bool {
        guard text.length > 0 else { return false }
        var found = false
        text.enumerateAttribute(.hcInlineCode, in: NSRange(location: 0, length: text.length)) { value, _, stop in
            if value is UIColor {
                found = true
                stop.pointee = true
            }
        }
        return found
    }

    /// Computes line-fragment-aware rounded pill rects for every `.hcInlineCode` run in `text`
    /// laid out at `width`.
    public static func pillRects(in text: NSAttributedString, width: CGFloat) -> [PillRect] {
        guard width > 0, width.isFinite, text.length > 0 else { return [] }
        let storage = NSTextStorage(attributedString: text)
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        manager.usesFontLeading = true
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        manager.ensureLayout(for: container)

        var pills: [PillRect] = []
        text.enumerateAttribute(.hcInlineCode, in: NSRange(location: 0, length: text.length)) { value, charRange, _ in
            guard let color = value as? UIColor, charRange.length > 0 else { return }
            let glyphRange = manager.glyphRange(forCharacterRange: charRange, actualCharacterRange: nil)
            guard glyphRange.location != NSNotFound, glyphRange.length > 0 else { return }
            manager.enumerateEnclosingRects(
                forGlyphRange: glyphRange,
                withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                in: container
            ) { rect, _ in
                guard rect.width > 0, rect.height > 0 else { return }
                let padded = rect.insetBy(dx: -horizontalPadding, dy: -verticalPadding)
                let minX = max(0, padded.minX)
                let maxX = min(width, padded.maxX)
                guard maxX > minX else { return }
                let clamped = CGRect(x: minX, y: max(0, padded.minY), width: maxX - minX, height: padded.height)
                pills.append(PillRect(rect: clamped, color: color))
            }
        }
        return pills
    }

    public static func draw(_ pills: [PillRect], in context: CGContext) {
        guard !pills.isEmpty else { return }
        context.saveGState()
        for pill in pills {
            let path = UIBezierPath(roundedRect: pill.rect, cornerRadius: cornerRadius)
            context.setFillColor(pill.color.cgColor)
            context.addPath(path.cgPath)
            context.fillPath()
        }
        context.restoreGState()
    }
}
#endif
