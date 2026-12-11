#if canImport(UIKit)
import SwiftUI
import UIKit

/// iOS composer input backed by a single `UITextView` (RFC-0003 F4.2/F4.3).
///
/// - One instance survives collapse/expand, so the caret, selection and IME state are kept.
/// - Return is decided in `shouldChangeTextIn` only when no marked (IME) text is pending.
/// - Hardware keyboard: ↑/↓ move the completion selection while completions are shown,
///   ⇧Return inserts a newline when Return sends.
/// - Large pastes are handed to `onLargePaste` instead of being inserted.
struct HCComposerTextView: UIViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    var placeholder: String
    var lineLimit: Int
    var minHeight: CGFloat
    var textColor: Color
    var placeholderColor: Color
    var returnKeySends: Bool
    var completionActive: Bool
    /// Return pressed with no IME composition. Return true when handled (completion applied or sent).
    var onReturn: () -> Bool
    var onMoveCompletion: (Int) -> Void
    var onLargePaste: (String) -> Void
    /// Paste with an image on the pasteboard (#188). Return true when handled as attachments.
    var onImagePaste: () -> Bool = { false }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> HCComposerUITextView {
        let view = HCComposerUITextView()
        view.delegate = context.coordinator
        view.coordinator = context.coordinator
        view.backgroundColor = .clear
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.isScrollEnabled = false
        view.accessibilityIdentifier = "chat-composer-input"
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.text = text
        return view
    }

    func updateUIView(_ view: HCComposerUITextView, context: Context) {
        context.coordinator.parent = self
        if view.text != text, view.markedTextRange == nil {
            view.text = text
        }
        view.textColor = UIColor(textColor)
        view.placeholderLabel.text = placeholder
        view.placeholderLabel.textColor = UIColor(placeholderColor)
        view.placeholderLabel.isHidden = HCComposerFocusPolicy.hidesPlaceholder(boundText: text, fieldText: view.text)
        view.returnKeyType = returnKeySends ? .send : .default
        view.accessibilityLabel = placeholder
        if isFocused, !view.isFirstResponder, view.window != nil {
            DispatchQueue.main.async { _ = view.becomeFirstResponder() }
        } else if !isFocused, view.isFirstResponder {
            DispatchQueue.main.async { _ = view.resignFirstResponder() }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView view: HCComposerUITextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        let lineHeight = view.font?.lineHeight ?? 20
        let key = HCComposerTextMeasurement.Key(width: width, text: view.text ?? "", lineHeight: lineHeight, font: view.font?.fontName ?? "", pointSize: view.font?.pointSize ?? 0)
        let fitting = context.coordinator.measurement.fittingHeight(for: key) {
            ceil(view.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
        }
        let (height, shouldScroll) = HCComposerTextMeasurement.resolve(
            fitting: fitting, lineHeight: lineHeight, minHeight: minHeight, lineLimit: lineLimit
        )
        if view.isScrollEnabled != shouldScroll {
            DispatchQueue.main.async { view.isScrollEnabled = shouldScroll }
        }
        return CGSize(width: width, height: height)
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: HCComposerTextView
        var insertsLiteralNewline = false
        var measurement = HCComposerTextMeasurement()

        init(_ parent: HCComposerTextView) { self.parent = parent }

        func textViewDidChange(_ textView: UITextView) {
            if parent.text != textView.text { parent.text = textView.text }
            (textView as? HCComposerUITextView)?.placeholderLabel.isHidden =
                HCComposerFocusPolicy.hidesPlaceholder(boundText: parent.text, fieldText: textView.text)
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            if !parent.isFocused { parent.isFocused = true }
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            if parent.isFocused { parent.isFocused = false }
        }

        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText replacement: String) -> Bool {
            guard replacement == "\n", textView.markedTextRange == nil, !insertsLiteralNewline else { return true }
            return !parent.onReturn()
        }
    }
}

final class HCComposerUITextView: UITextView {
    weak var coordinator: HCComposerTextView.Coordinator?
    let placeholderLabel = UILabel()

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        placeholderLabel.font = .preferredFont(forTextStyle: .body)
        placeholderLabel.adjustsFontForContentSizeCategory = true
        placeholderLabel.numberOfLines = 1
        placeholderLabel.isAccessibilityElement = false
        placeholderLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(placeholderLabel)
        NSLayoutConstraint.activate([
            placeholderLabel.leadingAnchor.constraint(equalTo: leadingAnchor),
            placeholderLabel.topAnchor.constraint(equalTo: topAnchor),
            placeholderLabel.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)), isEditable, HCPasteboardImageReader.hasImageContent {
            return true
        }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        if HCPasteboardImageReader.hasImageContent, coordinator?.parent.onImagePaste() == true {
            return
        }
        if let string = UIPasteboard.general.string,
           HCComposerPastePolicy.shouldCollapse(string),
           let coordinator {
            coordinator.parent.onLargePaste(string)
            return
        }
        super.paste(sender)
    }

    override var keyCommands: [UIKeyCommand]? {
        var commands = super.keyCommands ?? []
        if coordinator?.parent.completionActive == true {
            for (input, selector) in [(UIKeyCommand.inputUpArrow, #selector(completionUp)),
                                      (UIKeyCommand.inputDownArrow, #selector(completionDown))] {
                let command = UIKeyCommand(input: input, modifierFlags: [], action: selector)
                command.wantsPriorityOverSystemBehavior = true
                commands.append(command)
            }
        }
        if coordinator?.parent.returnKeySends == true {
            let newline = UIKeyCommand(input: "\r", modifierFlags: .shift, action: #selector(insertNewlineCommand))
            newline.wantsPriorityOverSystemBehavior = true
            commands.append(newline)
        }
        return commands
    }

    @objc private func completionUp() { coordinator?.parent.onMoveCompletion(-1) }
    @objc private func completionDown() { coordinator?.parent.onMoveCompletion(1) }

    @objc private func insertNewlineCommand() {
        guard markedTextRange == nil else { return }
        coordinator?.insertsLiteralNewline = true
        insertText("\n")
        coordinator?.insertsLiteralNewline = false
    }
}
#endif

#if canImport(UIKit)
extension HCKeyboardFramePolicy {
    /// Reads `keyboardFrameEnd` against the key window (screen coordinates on iOS 16+).
    @MainActor
    static func coversComposer(_ note: Notification) -> Bool {
        guard let endFrame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
              let window = UIApplication.shared.connectedScenes
                  .compactMap({ $0 as? UIWindowScene })
                  .flatMap(\.windows)
                  .first(where: \.isKeyWindow)
        else { return false }
        let inWindow = window.convert(endFrame, from: window.screen.coordinateSpace)
        return coversComposer(endFrame: inWindow, windowBounds: window.bounds)
    }
}
#endif
