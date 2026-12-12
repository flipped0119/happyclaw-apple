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

    /// Top and bottom text inset that centres one line of text inside `minHeight`.
    static func verticalInset(minHeight: CGFloat, lineHeight: CGFloat) -> CGFloat {
        max(0, floor((minHeight - lineHeight) / 2))
    }

    /// Clamps the fitted height between one line (or `minHeight`) and `lineLimit` lines.
    static func resolve(fitting: CGFloat, lineHeight: CGFloat, minHeight: CGFloat, lineLimit: Int, verticalInset: CGFloat = 0) -> (height: CGFloat, scrolls: Bool) {
        let maxHeight = ceil(lineHeight * CGFloat(max(lineLimit, 1)) + verticalInset * 2)
        return (min(max(fitting, minHeight, lineHeight), maxHeight), fitting > maxHeight)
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

    /// Whether the text view is out of step with the binding. Focus needs a window to take hold.
    static func needsSync(wantsFocus: Bool, isFirstResponder: Bool, inWindow: Bool, wantsScroll: Bool?, isScrollEnabled: Bool) -> Bool {
        if let wantsScroll, wantsScroll != isScrollEnabled { return true }
        if wantsFocus { return !isFirstResponder && inWindow }
        return isFirstResponder
    }
}
