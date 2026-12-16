import CoreGraphics

/// Remembers the composer text view's last few fitted heights.
///
/// SwiftUI asks a `UIViewRepresentable` for its size several times per layout pass, and the
/// composer is laid out on every keyboard frame and every frame of the capsule/card spring.
/// Each ask ran a full TextKit layout (`UITextView.sizeThatFits`), the largest app cost while
/// typing and streaming. The fitted height only depends on the width, the text (including
/// marked IME text) and the font, so it is reused until one of those changes. The text container
/// insets are fixed; if they ever vary with state, add them to `Key`.
struct HCComposerTextMeasurement {
    struct Key: Equatable {
        var width: CGFloat
        var text: String
        var lineHeight: CGFloat
        var font = ""
        var pointSize: CGFloat = 0
        var insets: [CGFloat] = []
    }

    static let capacity = 4

    private var entries: [(key: Key, fitting: CGFloat)] = []
    private(set) var measureCount = 0

    mutating func fittingHeight(for key: Key, measure: () -> CGFloat) -> CGFloat {
        if let index = entries.firstIndex(where: { $0.key == key }) {
            return entries[index].fitting
        }
        measureCount += 1
        let fitting = measure()
        entries.append((key, fitting))
        if entries.count > Self.capacity { entries.removeFirst() }
        return fitting
    }

    /// Quantizes proposed widths to half-point increments to avoid subpixel layout cache churn
    /// during keyboard and spring animations.
    static func quantizedWidth(_ width: CGFloat) -> CGFloat {
        (width * 2).rounded(.toNearestOrAwayFromZero) / 2
    }

    /// Returns `true` when `text` is guaranteed to exceed `lineLimit` visual lines at `width`,
    /// letting the caller short-circuit to `(maxHeight, scrolls: true)` in O(1) without running a
    /// full-document `UITextView.sizeThatFits` TextKit layout pass.
    static func isGuaranteedToOverflow(
        _ text: String,
        width: CGFloat,
        lineLimit: Int,
        pointSize: CGFloat = 17
    ) -> Bool {
        let safeLimit = max(1, lineLimit)
        let effectiveWidth = max(40, width)
        // Conservative lower bound on glyph advance (~0.28× pointSize covers narrow Latin punctuation)
        // plus a 2-line safety margin so short/medium drafts always take exact TextKit measurement.
        let minCharAdvance = max(4.0, pointSize * 0.28)
        let maxCharsPerLine = max(16.0, ceil(effectiveWidth / minCharAdvance))
        let charBudget = Int(ceil(maxCharsPerLine * Double(safeLimit + 2)))

        var newlines = 0
        var weightedUnits = 0
        var previousWasCR = false
        for scalar in text.unicodeScalars {
            if scalar == "\r" {
                newlines += 1
                previousWasCR = true
                if newlines >= safeLimit { return true }
                continue
            }
            if scalar == "\n" {
                if !previousWasCR {
                    newlines += 1
                    if newlines >= safeLimit { return true }
                }
                previousWasCR = false
                continue
            }
            previousWasCR = false
            weightedUnits += scalar.value >= 0x2E80 ? 3 : 1
            if weightedUnits > charBudget { return true }
        }
        return false
    }

    /// Top and bottom text inset that centres one line of text inside `minHeight`.
    static func verticalInset(minHeight: CGFloat, lineHeight: CGFloat) -> CGFloat {
        max(0, floor((minHeight - lineHeight) / 2))
    }

    /// Clamps the fitted height between one line (or `minHeight`) and `lineLimit` lines.
    static func resolve(fitting: CGFloat, lineHeight: CGFloat, minHeight: CGFloat, lineLimit: Int, verticalInset: CGFloat = 0) -> (height: CGFloat, scrolls: Bool) {
        let maxHeight = ceil(lineHeight * CGFloat(max(lineLimit, 1)) + verticalInset * 2)
        return (min(max(fitting, minHeight, lineHeight), maxHeight), fitting > maxHeight)
    }

    /// Resolves composer height with O(1) overflow short-circuiting for long drafts before falling
    /// back to cached TextKit measurement for drafts within the visible line budget.
    mutating func resolvedHeight(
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
            return (max(maxHeight, minHeight, lineHeight), true)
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

enum HCComposerFocusPolicy {
    /// A tap on the conversation while the composer holds the keyboard gives focus back to the list.
    /// With a hardware keyboard attached (iPad, Mac) there is no on-screen keyboard to clear, so
    /// a tap on the conversation keeps the composer focused.
    static func resignsOnConversationTap(composerFocused: Bool, keyboardShown: Bool, hardwareKeyboard: Bool = false) -> Bool {
        !hardwareKeyboard && (composerFocused || keyboardShown)
    }

    /// The placeholder hides as soon as the field holds anything, including uncommitted IME text.
    static func hidesPlaceholder(boundText: String, fieldText: String?) -> Bool {
        !boundText.isEmpty || !(fieldText ?? "").isEmpty
    }

    /// Whether the text view is out of step with the binding. Focus needs a window to take hold,
    /// and is suppressed while an end-editing transition is waiting for the binding to catch up.
    static func needsSync(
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
