import CoreGraphics

/// Remembers the composer text view's last few fitted heights using a bounded LRU cache keyed by
/// `(textHash, utf8Count, width, fontKey)` without retaining full draft strings (Alma `43b92f5e` parity).
///
/// SwiftUI asks a `UIViewRepresentable` for its size several times per layout pass, and the
/// composer is laid out on every keyboard frame and every frame of the capsule/card spring.
/// Each ask ran a full TextKit layout (`UITextView.sizeThatFits`), the largest app cost while
/// typing and streaming. The fitted height only depends on the width, the text (including
/// marked IME text), the font metrics, and text container insets, so it is reused until one of
/// those changes.
public struct HCComposerTextMeasurement {
    public struct Key: Hashable, Equatable, Sendable {
        public let textHash: UInt64
        public let textHashSecondary: UInt64
        public let utf8Count: Int
        public let width: CGFloat
        public let fontKey: String

        public init(
            width: CGFloat,
            text: String,
            lineHeight: CGFloat,
            font: String = "",
            pointSize: CGFloat = 0,
            insets: [CGFloat] = []
        ) {
            let hashes = HCComposerTextMeasurement.hashUTF8(text)
            self.textHash = hashes.primary
            self.textHashSecondary = hashes.secondary
            self.utf8Count = text.utf8.count
            self.width = width
            self.fontKey = HCComposerTextMeasurement.makeFontKey(
                font: font,
                pointSize: pointSize,
                lineHeight: lineHeight,
                insets: insets
            )
        }

        public init(
            textHash: UInt64,
            textHashSecondary: UInt64 = 0,
            utf8Count: Int,
            width: CGFloat,
            fontKey: String
        ) {
            self.textHash = textHash
            self.textHashSecondary = textHashSecondary
            self.utf8Count = utf8Count
            self.width = width
            self.fontKey = fontKey
        }
    }

    public static let capacity = 8

    public let maxEntries: Int
    private var storage: [Key: CGFloat] = [:]
    private var lruOrder: [Key] = []
    public private(set) var measureCount = 0
    public private(set) var cacheHitCount = 0

    public var cachedCount: Int { storage.count }

    public init(capacity: Int = Self.capacity) {
        self.maxEntries = max(1, capacity)
    }

    public mutating func clear() {
        storage.removeAll(keepingCapacity: true)
        lruOrder.removeAll(keepingCapacity: true)
    }

    public mutating func fittingHeight(for key: Key, measure: () -> CGFloat) -> CGFloat {
        // Non-finite widths (e.g. NaN) never equal themselves and would leak entries in `storage`.
        guard key.width.isFinite else {
            measureCount += 1
            return measure()
        }
        if let cached = storage[key] {
            cacheHitCount += 1
            if let idx = lruOrder.firstIndex(of: key), idx != lruOrder.count - 1 {
                lruOrder.remove(at: idx)
                lruOrder.append(key)
            }
            return cached
        }
        measureCount += 1
        let fitting = measure()
        storage[key] = fitting
        lruOrder.append(key)
        while lruOrder.count > maxEntries {
            let evicted = lruOrder.removeFirst()
            storage.removeValue(forKey: evicted)
        }
        return fitting
    }

    /// Deterministic dual 64-bit FNV-1a / Murmur-mixed hash over UTF-8 bytes so cache keys never
    /// retain multi-kilobyte draft strings while keeping collision probability negligible.
    static func hashUTF8(_ text: String) -> (primary: UInt64, secondary: UInt64) {
        var h1: UInt64 = 0xcbf2_9ce4_8422_2325
        var h2: UInt64 = 0x8422_2325_cbf2_9ce4
        for byte in text.utf8 {
            h1 ^= UInt64(byte)
            h1 &*= 0x0000_0100_0000_01b3
            h2 &*= 0x9e37_79b1_85eb_ca87
            h2 ^= UInt64(byte) &+ 0x27d4_eb2d
            h2 = (h2 << 13) | (h2 >> 51)
        }
        return (h1, h2)
    }

    static func makeFontKey(font: String, pointSize: CGFloat, lineHeight: CGFloat, insets: [CGFloat]) -> String {
        let insetPart = insets.map { String($0.bitPattern) }.joined(separator: ",")
        return "\(font)|\(pointSize.bitPattern)|\(lineHeight.bitPattern)|\(insetPart)"
    }

    /// Quantizes finite positive widths to half-point increments to avoid subpixel layout cache churn
    /// during keyboard and spring animations without overflowing near `CGFloat.greatestFiniteMagnitude`.
    public static func quantizedWidth(_ width: CGFloat) -> CGFloat {
        guard width.isFinite, width > 0, width < 1_000_000 else { return width }
        // Round down to half-point increments (clamped to >= 0.5 so sub-0.5pt transient widths never
        // degrade to unconstrained 0pt width in `UITextView.sizeThatFits`).
        return max(0.5, (width * 2).rounded(.down) / 2)
    }

    /// Returns `true` when `text` is guaranteed to exceed `lineLimit` visual lines at `width`,
    /// letting the caller short-circuit to `(maxHeight, scrolls: true)` in O(1) without running a
    /// full-document `UITextView.sizeThatFits` TextKit layout pass.
    public static func isGuaranteedToOverflow(
        _ text: String,
        width: CGFloat,
        lineLimit: Int,
        pointSize: CGFloat = 17
    ) -> Bool {
        guard width.isFinite, width > 0, width < 100_000, lineLimit > 0, lineLimit <= 10_000 else {
            return false
        }
        let safePointSize: CGFloat = (pointSize.isFinite && pointSize > 0) ? pointSize : 17
        let effectiveWidth = max(40, width)
        // Conservative lower bound on glyph advance (~0.22× pointSize covers narrowest Latin glyphs
        // even at xSmall Dynamic Type) plus a 2-line safety margin so short/medium drafts always
        // take exact TextKit measurement.
        let minCharAdvance = max(1.0, safePointSize * 0.22)
        let maxCharsPerLine = max(16.0, ceil(effectiveWidth / minCharAdvance))
        let rawBudget = ceil(maxCharsPerLine * Double(lineLimit + 2))
        guard rawBudget.isFinite, rawBudget < Double(Int.max / 4) else { return false }
        let charBudget = Int(rawBudget)

        var newlines = 0
        var weightedUnits = 0
        var previousWasCR = false
        for scalar in text.unicodeScalars {
            if scalar == "\r" {
                newlines += 1
                previousWasCR = true
                if newlines >= lineLimit { return true }
                continue
            }
            if scalar == "\n" {
                if !previousWasCR {
                    newlines += 1
                    if newlines >= lineLimit { return true }
                }
                previousWasCR = false
                continue
            }
            previousWasCR = false
            // Skip zero-width/combining/emoji-modifier scalars so ZWJ sequences and variation selectors
            // never inflate width estimates.
            if Self.isZeroWidthOrCombining(scalar) { continue }
            weightedUnits += Self.isWideEastAsian(scalar) ? 3 : 1
            if weightedUnits > charBudget { return true }
        }
        return false
    }

    private static func isZeroWidthOrCombining(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        if (0x1F3FB...0x1F3FF).contains(v) { return true } // Emoji skin-tone modifiers
        if scalar.properties.isDefaultIgnorableCodePoint { return true }
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .enclosingMark, .format:
            return true
        case .spaceSeparator:
            // Thin/hair/six-per-em spaces render at ~0.1–0.2 em, below the per-char lower bound;
            // only the regular space keeps its weight.
            return v != 0x20
        default:
            return false
        }
    }

    /// True only for East Asian wide/full-width ideographs and full-width punctuation
    /// (excludes half-width katakana `U+FF61...U+FF9F` and Emoji combining sequences).
    private static func isWideEastAsian(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x2E80...0x9FFF,
             0xAC00...0xD7AF,
             0xF900...0xFAFF,
             0xFF01...0xFF60,
             0xFFE0...0xFFE6,
             0x20000...0x323AF:
            return true
        default:
            return false
        }
    }

    /// Top and bottom text inset that centres one line of text inside `minHeight`.
    public static func verticalInset(minHeight: CGFloat, lineHeight: CGFloat) -> CGFloat {
        max(0, floor((minHeight - lineHeight) / 2))
    }

    /// Clamps the fitted height between one line (or `minHeight`) and `lineLimit` lines.
    public static func resolve(fitting: CGFloat, lineHeight: CGFloat, minHeight: CGFloat, lineLimit: Int, verticalInset: CGFloat = 0) -> (height: CGFloat, scrolls: Bool) {
        let maxHeight = ceil(lineHeight * CGFloat(max(lineLimit, 1)) + verticalInset * 2)
        return (min(max(fitting, minHeight, lineHeight), maxHeight), fitting > maxHeight)
    }

    /// Resolves composer height with O(1) overflow short-circuiting for long drafts before falling
    /// back to cached TextKit measurement for drafts within the visible line budget.
    public mutating func resolvedHeight(
        text: String,
        width: CGFloat,
        lineHeight: CGFloat,
        minHeight: CGFloat,
        lineLimit: Int,
        font: String = "",
        pointSize: CGFloat = 17,
        insets: [CGFloat] = [],
        verticalInset: CGFloat = 0,
        measure: () -> CGFloat
    ) -> (height: CGFloat, scrolls: Bool) {
        let qWidth = Self.quantizedWidth(width)
        let maxHeight = ceil(lineHeight * CGFloat(max(lineLimit, 1)) + verticalInset * 2)
        if Self.isGuaranteedToOverflow(text, width: qWidth, lineLimit: lineLimit, pointSize: pointSize > 0 ? pointSize : 17) {
            return Self.resolve(
                fitting: maxHeight + 1,
                lineHeight: lineHeight,
                minHeight: minHeight,
                lineLimit: lineLimit,
                verticalInset: verticalInset
            )
        }
        let key = Key(width: qWidth, text: text, lineHeight: lineHeight, font: font, pointSize: pointSize, insets: insets)
        let fitting = fittingHeight(for: key, measure: measure)
        return Self.resolve(
            fitting: fitting,
            lineHeight: lineHeight,
            minHeight: minHeight,
            lineLimit: lineLimit,
            verticalInset: verticalInset
        )
    }
}

public enum HCComposerFocusPolicy {
    /// A tap on the conversation while the composer holds the keyboard gives focus back to the list.
    /// With a hardware keyboard attached (iPad, Mac) there is no on-screen keyboard to clear, so
    /// a tap on the conversation keeps the composer focused.
    public static func resignsOnConversationTap(composerFocused: Bool, keyboardShown: Bool, hardwareKeyboard: Bool = false) -> Bool {
        !hardwareKeyboard && (composerFocused || keyboardShown)
    }

    /// The placeholder hides as soon as the field holds anything, including uncommitted IME text.
    public static func hidesPlaceholder(boundText: String, fieldText: String?) -> Bool {
        !boundText.isEmpty || !(fieldText ?? "").isEmpty
    }

    /// Whether the text view is out of step with the binding. Focus needs a window to take hold,
    /// and is suppressed while an end-editing transition is waiting for the binding to catch up.
    public static func needsSync(
        wantsFocus: Bool,
        isFirstResponder: Bool,
        inWindow: Bool,
        wantsScroll: Bool?,
        isScrollEnabled: Bool,
        pendingEndEditingSync: Bool = false
    ) -> Bool {
        if let wantsScroll, wantsScroll != isScrollEnabled { return true }
        if wantsFocus { return !pendingEndEditingSync && !isFirstResponder && inWindow }
        return isFirstResponder
    }
}

/// Pure single-line layout & scroll-flush skip policy for `HCComposerTextView`.
///
/// While a draft stays on a single non-overflowing line (`!isScrollEnabled`, no newlines),
/// including during CJK IME marked-text composition, UIKit already positions the caret cleanly
/// without forcing a synchronous `layoutIfNeeded()` or `scrollRangeToVisible(_:)` pass on every
/// keystroke.
public enum HCComposerSingleLineScrollPolicy {
    public static func shouldSkipLayoutAndScroll(
        isScrollEnabled: Bool,
        text: String,
        hasMarkedText: Bool
    ) -> Bool {
        guard !isScrollEnabled else { return false }
        // Even with active CJK IME marked text, a single-line non-overflowing field does not
        // need a forced layout flush or scroll-to-caret adjustment.
        if hasMarkedText {
            return !text.contains(where: \.isNewline)
        }
        return !text.contains(where: \.isNewline)
    }
}
