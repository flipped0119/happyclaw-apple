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
public struct HCComposerTextView: UIViewRepresentable {
    @Binding public var text: String
    @Binding public var isFocused: Bool
    public var placeholder: String
    public var lineLimit: Int
    public var minHeight: CGFloat
    /// Centres a single line inside `minHeight` (the capsule composer); otherwise text sits at the top.
    public var centersSingleLine: Bool = false
    /// Text insets when not centring a single line. Kept inside the text view so the whole padded
    /// area takes taps (caret placement, long-press selection) instead of a dead SwiftUI margin.
    public var contentInsets: UIEdgeInsets = .zero
    public var textColor: Color
    public var placeholderColor: Color
    public var returnKeySends: Bool
    /// True whenever an on-screen software keyboard (docked or iPad floating) is visible.
    /// When both an external physical keyboard and floating soft keyboard are present with
    /// `returnKeySends == true`, physical Return sends via `pressesBegan`/`UIKeyCommand` while
    /// soft-keyboard Return inserts a literal newline.
    public var isSoftwareKeyboardVisible: Bool = false
    public var completionNavigationActive: Bool
    public var completionDismissActive: Bool = false
    /// Return pressed with no IME composition. Return true when handled (completion applied or sent).
    public var onReturn: () -> Bool
    /// Verified physical hardware keyboard Return (no Shift/Option/Cmd/Ctrl, no IME marked text).
    /// Falls back to `onReturn` when `nil`.
    public var onHardwareReturn: (() -> Bool)? = nil
    public var onMoveCompletion: (Int) -> Void
    public var onDismissCompletion: () -> Void = {}
    public var onLargePaste: (String) -> Void
    /// Paste with an image on the pasteboard (#188). Return true when handled as attachments.
    public var onImagePaste: () -> Bool = { false }
    /// Lets the composer commit a pending IME composition right before it sends.
    public var compositionCommitter: HCComposerCompositionCommitter?
    public var escapeCommandActive: Bool = false
    public var onCommandReturn: (() -> Void)? = nil
    public var onCommandShiftReturn: (() -> Void)? = nil
    public var onTabCompletion: (() -> Void)? = nil
    public var onEscape: (() -> Void)? = nil
    public var onSelectionChange: ((HCComposerCaretSelection) -> Void)? = nil
    public var selectionResetGeneration: UInt64 = 0

    public init(
        text: Binding<String>,
        isFocused: Binding<Bool>,
        placeholder: String,
        lineLimit: Int,
        minHeight: CGFloat,
        centersSingleLine: Bool = false,
        contentInsets: UIEdgeInsets = .zero,
        textColor: Color,
        placeholderColor: Color,
        returnKeySends: Bool,
        isSoftwareKeyboardVisible: Bool = false,
        completionNavigationActive: Bool,
        completionDismissActive: Bool = false,
        onReturn: @escaping () -> Bool,
        onHardwareReturn: (() -> Bool)? = nil,
        onMoveCompletion: @escaping (Int) -> Void,
        onDismissCompletion: @escaping () -> Void = {},
        onLargePaste: @escaping (String) -> Void,
        onImagePaste: @escaping () -> Bool = { false },
        compositionCommitter: HCComposerCompositionCommitter? = nil,
        escapeCommandActive: Bool = false,
        onCommandReturn: (() -> Void)? = nil,
        onCommandShiftReturn: (() -> Void)? = nil,
        onTabCompletion: (() -> Void)? = nil,
        onEscape: (() -> Void)? = nil,
        onSelectionChange: ((HCComposerCaretSelection) -> Void)? = nil,
        selectionResetGeneration: UInt64 = 0
    ) {
        self._text = text
        self._isFocused = isFocused
        self.placeholder = placeholder
        self.lineLimit = lineLimit
        self.minHeight = minHeight
        self.centersSingleLine = centersSingleLine
        self.contentInsets = contentInsets
        self.textColor = textColor
        self.placeholderColor = placeholderColor
        self.returnKeySends = returnKeySends
        self.isSoftwareKeyboardVisible = isSoftwareKeyboardVisible
        self.completionNavigationActive = completionNavigationActive
        self.completionDismissActive = completionDismissActive
        self.onReturn = onReturn
        self.onHardwareReturn = onHardwareReturn
        self.onMoveCompletion = onMoveCompletion
        self.onDismissCompletion = onDismissCompletion
        self.onLargePaste = onLargePaste
        self.onImagePaste = onImagePaste
        self.compositionCommitter = compositionCommitter
        self.escapeCommandActive = escapeCommandActive
        self.onCommandReturn = onCommandReturn
        self.onCommandShiftReturn = onCommandShiftReturn
        self.onTabCompletion = onTabCompletion
        self.onEscape = onEscape
        self.onSelectionChange = onSelectionChange
        self.selectionResetGeneration = selectionResetGeneration
    }

    public func makeCoordinator() -> Coordinator { Coordinator(self) }

    public func makeUIView(context: Context) -> HCComposerUITextView {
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
        context.coordinator.lastSyncedText = text
        compositionCommitter?.view = view
        return view
    }

    public func updateUIView(_ view: HCComposerUITextView, context: Context) {
        context.coordinator.parent = self
        if !isFocused { context.coordinator.pendingEndEditingSync = false }
        compositionCommitter?.view = view
        var didApplyExternalText = false
        switch HCComposerIMEPolicy.externalUpdate(
            boundText: text,
            fieldText: view.text ?? "",
            lastSyncedText: context.coordinator.lastSyncedText,
            hasMarkedText: view.markedTextRange != nil
        ) {
        case .keep:
            break
        case let .apply(discardComposition):
            // The binding changed from outside (sent, cleared, switched session) while the IME was
            // still composing: drop the composition, otherwise the old pinyin stays in the field and
            // comes back into the draft when the IME commits it.
            context.coordinator.isApplyingExternalText = true
            if discardComposition { view.unmarkText() }
            view.text = text
            context.coordinator.isApplyingExternalText = false
            didApplyExternalText = true
        }
        context.coordinator.lastSyncedText = text
        if let offset = compositionCommitter?.consumePendingSelectionUTF16Offset() {
            let currentText = view.text ?? ""
            let clamped = min(max(0, offset), currentText.utf16.count)
            context.coordinator.cancelPendingExternalSelectionSync()
            context.coordinator.isApplyingExternalText = true
            view.selectedRange = NSRange(location: clamped, length: 0)
            context.coordinator.lastReportedSelection = HCComposerAutocompleteTrigger.containsTriggerCandidate(currentText)
                ? .caret(utf16Offset: clamped) : .endOfText
            context.coordinator.isApplyingExternalText = false
            if view.isScrollEnabled { context.coordinator.scrollCaretToVisible(view) }
        } else if didApplyExternalText || context.coordinator.lastSelectionResetGeneration != selectionResetGeneration {
            if context.coordinator.lastSelectionResetGeneration != selectionResetGeneration {
                context.coordinator.lastSelectionResetGeneration = selectionResetGeneration
                context.coordinator.lastReportedSelection = .endOfText
            }
            context.coordinator.scheduleExternalSelectionSync(view)
        }
        if context.coordinator.appliedTextColor != textColor {
            view.textColor = UIColor(textColor)
            context.coordinator.appliedTextColor = textColor
        }
        // Centre a single line inside minHeight: the text and placeholder sat on the top edge.
        let insets: UIEdgeInsets
        if centersSingleLine {
            let inset = HCComposerTextMeasurement.verticalInset(minHeight: minHeight, lineHeight: view.font?.lineHeight ?? 20)
            insets = UIEdgeInsets(top: inset, left: 0, bottom: inset, right: 0)
        } else {
            insets = contentInsets
        }
        if view.textContainerInset != insets {
            view.textContainerInset = insets
            view.placeholderTop?.constant = insets.top
            view.placeholderLeading?.constant = insets.left
            view.placeholderTrailing?.constant = -insets.right
            view.invalidateIntrinsicContentSize()
        }
        if view.placeholderLabel.text != placeholder { view.placeholderLabel.text = placeholder }
        if context.coordinator.appliedPlaceholderColor != placeholderColor {
            view.placeholderLabel.textColor = UIColor(placeholderColor)
            context.coordinator.appliedPlaceholderColor = placeholderColor
        }
        context.coordinator.updatePlaceholderVisibility(view)
        let returnType: UIReturnKeyType = (returnKeySends && !isSoftwareKeyboardVisible) ? .send : .default
        if view.returnKeyType != returnType { view.returnKeyType = returnType }
        if view.accessibilityLabel != placeholder { view.accessibilityLabel = placeholder }
        context.coordinator.requestSync(view)
    }

    public func sizeThatFits(_ proposal: ProposedViewSize, uiView view: HCComposerUITextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        let lineHeight = view.font?.lineHeight ?? 20
        let i = view.textContainerInset
        let (height, shouldScroll) = context.coordinator.measurement.resolvedHeight(
            text: view.text ?? "",
            width: width,
            lineHeight: lineHeight,
            minHeight: minHeight,
            lineLimit: lineLimit,
            font: view.font?.fontName ?? "",
            pointSize: view.font?.pointSize ?? 17,
            insets: [i.top, i.left, i.bottom, i.right],
            verticalInset: (i.top + i.bottom) / 2
        ) {
            // Lay out at the same quantized width the cache key uses, so a cached height is exact
            // for every width that maps to that key.
            ceil(view.sizeThatFits(CGSize(width: HCComposerTextMeasurement.quantizedWidth(width), height: .greatestFiniteMagnitude)).height)
        }
        context.coordinator.desiredScrollEnabled = shouldScroll
        if view.isScrollEnabled != shouldScroll { context.coordinator.requestSync(view) }
        return CGSize(width: width, height: height)
    }

    @MainActor
    public final class Coordinator: NSObject, UITextViewDelegate {
        public var parent: HCComposerTextView
        public var insertsLiteralNewline = false
        public var measurement = HCComposerTextMeasurement()
        /// The text both the field and the binding last agreed on; tells a lagging binding
        /// (mid-composition) apart from an external change.
        public var lastSyncedText = ""
        public var isApplyingExternalText = false
        public var lastReportedSelection: HCComposerCaretSelection = .endOfText
        fileprivate var lastSelectionResetGeneration: UInt64 = 0
        private var externalSelectionSyncGeneration: UInt64 = 0
        fileprivate var appliedTextColor: Color?
        fileprivate var appliedPlaceholderColor: Color?
        /// Prevents synchronous redraws during `resignFirstResponder()` from bouncing focus back
        /// before the deferred `isFocused = false` binding update lands. Auto-clears on the next
        /// main-queue turn so same-frame `true → false → true` re-focus requests can never deadlock.
        public var pendingEndEditingSync = false
        public private(set) var endEditingGeneration: UInt64 = 0

        /// Set by `sizeThatFits`; applied outside layout because UIKit forbids it mid-pass.
        public var desiredScrollEnabled: Bool?
        private var syncScheduled = false
        public private(set) var focusTransitionGeneration: UInt64 = 0

        public init(_ parent: HCComposerTextView) { self.parent = parent }

        public func cancelPendingFocusTransitions() {
            focusTransitionGeneration &+= 1
            syncScheduled = false
        }

        /// Coalesces focus and scroll changes into one `RunLoop.main.perform` hop outside SwiftUI's
        /// `updateUIView` / `didMoveToWindow` AttributeGraph transaction.
        /// Calling `becomeFirstResponder()` or `resignFirstResponder()` synchronously inside
        /// `AG::Graph::UpdateStack::update()` re-enters SwiftUI's responder bridge and can deadlock.
        /// The hop reads the latest binding instead of a captured intent, and generation guards
        /// ensure stale queued focus transitions are cancelled cleanly on opposite transitions.
        public func requestSync(_ view: HCComposerUITextView) {
            guard !syncScheduled, HCComposerFocusPolicy.needsSync(
                wantsFocus: parent.isFocused, isFirstResponder: view.isFirstResponder, inWindow: view.window != nil,
                wantsScroll: desiredScrollEnabled, isScrollEnabled: view.isScrollEnabled,
                pendingEndEditingSync: pendingEndEditingSync
            ) else { return }
            syncScheduled = true
            focusTransitionGeneration &+= 1
            let generation = focusTransitionGeneration
            RunLoop.main.perform(inModes: [.common]) { [weak self, weak view] in
                MainActor.assumeIsolated {
                    guard let self, self.focusTransitionGeneration == generation else { return }
                    self.syncScheduled = false
                    if let view { self.applySync(view) }
                }
            }
        }

        public func applySync(_ view: HCComposerUITextView) {
            if let want = desiredScrollEnabled, view.isScrollEnabled != want {
                view.isScrollEnabled = want
                if want { scrollCaretToVisible(view) }
            }
            if parent.isFocused, !pendingEndEditingSync, !view.isFirstResponder, view.window != nil {
                _ = view.becomeFirstResponder()
            } else if !parent.isFocused, view.isFirstResponder {
                _ = view.resignFirstResponder()
            }
        }

        public func textViewDidChange(_ textView: UITextView) {
            guard !isApplyingExternalText else { return }
            lastSyncedText = textView.text
            if parent.text != textView.text { parent.text = textView.text }
            syncSelectionIfNeeded(textView)
            if let view = textView as? HCComposerUITextView { updatePlaceholderVisibility(view) }
            let skipSingleLine = HCComposerSingleLineScrollPolicy.shouldSkipLayoutAndScroll(
                isScrollEnabled: textView.isScrollEnabled,
                text: textView.text ?? "",
                hasMarkedText: textView.markedTextRange != nil
            )
            if !skipSingleLine, textView.isScrollEnabled {
                scrollCaretToVisible(textView)
            }
        }

        fileprivate func updatePlaceholderVisibility(_ view: HCComposerUITextView) {
            let hidden = HCComposerFocusPolicy.hidesPlaceholder(boundText: parent.text, fieldText: view.text)
            if view.placeholderLabel.isHidden != hidden { view.placeholderLabel.isHidden = hidden }
        }

        public func scrollCaretToVisible(_ textView: UITextView) {
            if HCComposerSingleLineScrollPolicy.shouldSkipLayoutAndScroll(
                isScrollEnabled: textView.isScrollEnabled,
                text: textView.text ?? "",
                hasMarkedText: textView.markedTextRange != nil
            ) {
                return
            }
            let count = (textView.text as NSString?)?.length ?? 0
            let selection = textView.selectedRange
            let location = min(max(0, selection.location), count)
            let length = min(max(0, selection.length), count - location)
            textView.scrollRangeToVisible(NSRange(location: location, length: length))
        }

        public func textViewDidChangeSelection(_ textView: UITextView) {
            guard !isApplyingExternalText else { return }
            externalSelectionSyncGeneration &+= 1
            syncSelectionIfNeeded(textView)
        }

        fileprivate func cancelPendingExternalSelectionSync() {
            externalSelectionSyncGeneration &+= 1
        }

        fileprivate func scheduleExternalSelectionSync(_ view: UITextView) {
            externalSelectionSyncGeneration &+= 1
            let generation = externalSelectionSyncGeneration
            let expectedText = view.text ?? ""
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self, let view,
                      self.externalSelectionSyncGeneration == generation,
                      (view.text ?? "") == expectedText else { return }
                self.syncSelectionIfNeeded(view)
            }
        }

        private func syncSelectionIfNeeded(_ textView: UITextView) {
            let text = textView.text ?? ""
            let nextSelection: HCComposerCaretSelection
            if HCComposerAutocompleteTrigger.containsTriggerCandidate(text) {
                let selection = textView.selectedRange
                nextSelection = selection.length == 0
                    ? .caret(utf16Offset: selection.location)
                    : .rangeSelection
            } else {
                nextSelection = .endOfText
            }
            guard lastReportedSelection != nextSelection else { return }
            lastReportedSelection = nextSelection
            parent.onSelectionChange?(nextSelection)
        }

        public func textViewDidBeginEditing(_ textView: UITextView) {
            cancelPendingFocusTransitions()
            endEditingGeneration &+= 1
            pendingEndEditingSync = false
            if !parent.isFocused { parent.isFocused = true }
        }

        public func textViewDidEndEditing(_ textView: UITextView) {
            cancelPendingFocusTransitions()
            if parent.isFocused {
                pendingEndEditingSync = true
                endEditingGeneration &+= 1
                let generation = endEditingGeneration
                parent.isFocused = false
                RunLoop.main.perform(inModes: [.common]) { [weak self, weak textView] in
                    MainActor.assumeIsolated {
                        guard let self, self.endEditingGeneration == generation, self.pendingEndEditingSync else { return }
                        self.pendingEndEditingSync = false
                        if let composerView = textView as? HCComposerUITextView {
                            self.requestSync(composerView)
                        }
                    }
                }
            } else {
                pendingEndEditingSync = false
            }
        }

        public func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText replacement: String) -> Bool {
            guard replacement == "\n" else { return true }
            let decision = HCComposerHardwareReturnPolicy.resolve(
                returnKeySends: parent.returnKeySends,
                isSoftwareKeyboardVisible: parent.isSoftwareKeyboardVisible,
                completionNavigationActive: parent.completionNavigationActive,
                source: .textInsertion,
                hasMarkedText: textView.markedTextRange != nil,
                insertsLiteralNewline: insertsLiteralNewline
            )
            guard decision == .sendOrComplete else { return true }
            return !parent.onReturn()
        }
    }
}

/// Handle the composer keeps so a send can first commit whatever the IME is composing:
/// the binding already holds the raw marked text, and sending it as-is leaves the
/// composition behind in the field.
@MainActor
public final class HCComposerCompositionCommitter {
    public weak var view: HCComposerUITextView?
    public var pendingSelectionUTF16Offset: Int?

    public init() {}

    public func consumePendingSelectionUTF16Offset() -> Int? {
        defer { pendingSelectionUTF16Offset = nil }
        return pendingSelectionUTF16Offset
    }

    public func commit() {
        guard let view else { return }
        let hadMarked = view.markedTextRange != nil
        if hadMarked {
            view.unmarkText()
        }
        if hadMarked || (view.text ?? "") != (view.coordinator?.parent.text ?? "") {
            view.coordinator?.textViewDidChange(view)
        }
    }
}

public final class HCComposerUITextView: UITextView {
    /// Tracks whether the real composer has mounted so idle launch prewarm can skip offscreen TextKit init.
    @MainActor public private(set) static var hasBeenInstantiated = false

    public weak var coordinator: HCComposerTextView.Coordinator?
    public let placeholderLabel = UILabel()
    public var placeholderTop: NSLayoutConstraint?
    public var placeholderLeading: NSLayoutConstraint?
    public var placeholderTrailing: NSLayoutConstraint?
    private var consumedHardwareReturnPresses: Set<ObjectIdentifier> = []

    public override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        Self.hasBeenInstantiated = true
        placeholderLabel.font = .preferredFont(forTextStyle: .body)
        placeholderLabel.adjustsFontForContentSizeCategory = true
        placeholderLabel.numberOfLines = 1
        placeholderLabel.isAccessibilityElement = false
        placeholderLabel.isUserInteractionEnabled = false
        placeholderLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(placeholderLabel)
        // Pinned to the frame layout guide so the label stays put while the text scrolls.
        let top = placeholderLabel.topAnchor.constraint(equalTo: frameLayoutGuide.topAnchor)
        let leading = placeholderLabel.leadingAnchor.constraint(equalTo: frameLayoutGuide.leadingAnchor)
        let trailing = placeholderLabel.trailingAnchor.constraint(lessThanOrEqualTo: frameLayoutGuide.trailingAnchor)
        placeholderTop = top
        placeholderLeading = leading
        placeholderTrailing = trailing
        NSLayoutConstraint.activate([leading, top, trailing])
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { nil }

    /// A focus request made before the view joined a window is honoured on attach.
    public override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { coordinator?.requestSync(self) }
    }

    public override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)), isEditable, HCPasteboardImageReader.hasImageContent {
            return true
        }
        return super.canPerformAction(action, withSender: sender)
    }

    public override func paste(_ sender: Any?) {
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

    public override var keyCommands: [UIKeyCommand]? {
        guard markedTextRange == nil, let parent = coordinator?.parent else { return super.keyCommands }
        var commands = super.keyCommands ?? []
        func add(_ input: String, _ modifiers: UIKeyModifierFlags, _ action: Selector) {
            let command = UIKeyCommand(input: input, modifierFlags: modifiers, action: action)
            command.wantsPriorityOverSystemBehavior = true
            commands.append(command)
        }
        if parent.completionNavigationActive {
            add(UIKeyCommand.inputUpArrow, [], #selector(completionUp))
            add(UIKeyCommand.inputDownArrow, [], #selector(completionDown))
            if parent.onTabCompletion != nil { add("\t", [], #selector(tabCompletion)) }
        }
        if parent.escapeCommandActive || parent.completionDismissActive {
            add(UIKeyCommand.inputEscape, [], #selector(completionDismiss))
        }
        if parent.returnKeySends {
            add("\r", .shift, #selector(insertNewlineCommand))
            add("\r", .alternate, #selector(insertNewlineCommand))
            if parent.isSoftwareKeyboardVisible {
                // Keep system/IME priority (`wantsPriorityOverSystemBehavior = false`) so CJK IME
                // candidate confirmation still owns Return while composing, while plain hardware
                // Return sends even when an iPad floating soft keyboard is simultaneously shown.
                let hardwareReturn = UIKeyCommand(input: "\r", modifierFlags: [], action: #selector(hardwareReturnCommand))
                hardwareReturn.wantsPriorityOverSystemBehavior = false
                commands.append(hardwareReturn)
            }
        }
        if parent.onCommandReturn != nil { add("\r", .command, #selector(commandReturn)) }
        if parent.onCommandShiftReturn != nil { add("\r", [.command, .shift], #selector(commandShiftReturn)) }
        return commands
    }

    public override func resignFirstResponder() -> Bool {
        consumedHardwareReturnPresses.removeAll()
        return super.resignFirstResponder()
    }

    public override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard let coordinator else {
            super.pressesBegan(presses, with: event)
            return
        }
        var remaining = Set<UIPress>()
        var handledAny = false
        for press in presses {
            if handleHardwareReturnPressIfNeeded(press, coordinator: coordinator) {
                consumedHardwareReturnPresses.insert(ObjectIdentifier(press))
                handledAny = true
            } else {
                remaining.insert(press)
            }
        }
        if !remaining.isEmpty {
            super.pressesBegan(remaining, with: event)
        } else if !handledAny {
            super.pressesBegan(presses, with: event)
        }
    }

    public override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let remaining = presses.filter { consumedHardwareReturnPresses.remove(ObjectIdentifier($0)) == nil }
        if !remaining.isEmpty {
            super.pressesEnded(remaining, with: event)
        }
    }

    public override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let remaining = presses.filter { consumedHardwareReturnPresses.remove(ObjectIdentifier($0)) == nil }
        if !remaining.isEmpty {
            super.pressesCancelled(remaining, with: event)
        }
    }

    private func handleHardwareReturnPressIfNeeded(
        _ press: UIPress,
        coordinator: HCComposerTextView.Coordinator
    ) -> Bool {
        guard let key = press.key,
              key.keyCode == .keyboardReturnOrEnter
                  || key.keyCode == .keyboardReturn
                  || key.keyCode == .keypadEnter else {
            return false
        }
        let flags = key.modifierFlags
        let decision = HCComposerHardwareReturnPolicy.resolve(
            returnKeySends: coordinator.parent.returnKeySends,
            isSoftwareKeyboardVisible: coordinator.parent.isSoftwareKeyboardVisible,
            completionNavigationActive: coordinator.parent.completionNavigationActive,
            source: .hardwareKey,
            hasMarkedText: markedTextRange != nil,
            insertsLiteralNewline: coordinator.insertsLiteralNewline,
            shiftPressed: flags.contains(.shift),
            optionPressed: flags.contains(.alternate),
            commandPressed: flags.contains(.command),
            controlPressed: flags.contains(.control)
        )
        guard decision == .sendOrComplete else { return false }
        let handler = coordinator.parent.onHardwareReturn ?? coordinator.parent.onReturn
        return handler()
    }

    @objc private func hardwareReturnCommand() {
        guard markedTextRange == nil, let coordinator else { return }
        let decision = HCComposerHardwareReturnPolicy.resolve(
            returnKeySends: coordinator.parent.returnKeySends,
            isSoftwareKeyboardVisible: coordinator.parent.isSoftwareKeyboardVisible,
            completionNavigationActive: coordinator.parent.completionNavigationActive,
            source: .hardwareKey,
            hasMarkedText: false,
            insertsLiteralNewline: coordinator.insertsLiteralNewline
        )
        let handler = coordinator.parent.onHardwareReturn ?? coordinator.parent.onReturn
        if decision == .sendOrComplete, handler() {
            return
        }
        insertNewlineCommand()
    }

    @objc private func commandReturn() {
        guard markedTextRange == nil else { return }
        coordinator?.parent.onCommandReturn?()
    }

    @objc private func commandShiftReturn() {
        guard markedTextRange == nil else { return }
        coordinator?.parent.onCommandShiftReturn?()
    }

    @objc private func tabCompletion() {
        guard markedTextRange == nil, coordinator?.parent.completionNavigationActive == true else { return }
        coordinator?.parent.onTabCompletion?()
    }

    @objc private func completionUp() {
        guard markedTextRange == nil else { return }
        coordinator?.parent.onMoveCompletion(-1)
    }

    @objc private func completionDown() {
        guard markedTextRange == nil else { return }
        coordinator?.parent.onMoveCompletion(1)
    }

    @objc private func completionDismiss() {
        guard markedTextRange == nil, let parent = coordinator?.parent,
              parent.escapeCommandActive || parent.completionDismissActive else { return }
        (parent.onEscape ?? parent.onDismissCompletion)()
    }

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
    /// Source-compatible overload that reads `keyboardFrameEnd` against the active key window.
    /// Prefer `coversComposer(_:in:)` whenever a local window anchor is available.
    @MainActor
    public static func coversComposer(_ note: Notification) -> Bool {
        coversComposer(note, in: nil)
    }

    /// Reads `keyboardFrameEnd` against the provided window (falling back to the active foreground
    /// key window only when `window` is nil), converting from `(note.object as? UIScreen)?.coordinateSpace`
    /// instead of reading the window's screen directly.
    @MainActor
    public static func coversComposer(_ note: Notification, in window: UIWindow?) -> Bool {
        guard let endFrame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
              let targetWindow = window ?? activeKeyWindow()
        else { return false }
        let inWindow: CGRect
        if let screen = note.object as? UIScreen {
            inWindow = targetWindow.convert(endFrame, from: screen.coordinateSpace)
        } else {
            inWindow = targetWindow.convert(endFrame, from: nil as UIWindow?)
        }
        return coversComposer(endFrame: inWindow, windowBounds: targetWindow.bounds)
    }

    @MainActor
    private static func activeKeyWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let preferred = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        return preferred?.windows.first(where: \.isKeyWindow)
            ?? scenes.flatMap(\.windows).first(where: \.isKeyWindow)
    }
}
#endif

/// Origin of a Return / newline event in the UIKit composer (`HCComposerTextView`).
public enum HCComposerReturnSource: Equatable, Sendable {
    /// Physical hardware keyboard press (`pressesBegan` / `UIKeyCommand`).
    case hardwareKey
    /// Text-input insertion (`shouldChangeTextIn` with `"\n"`), including iPad floating/docked soft keyboards.
    case textInsertion
}

/// Resolution for a Return key event in `HCComposerTextView`.
public enum HCComposerHardwareReturnDecision: Equatable, Sendable {
    /// Invoke completion / send handler.
    case sendOrComplete
    /// Insert a literal newline character into the draft.
    case insertNewline
    /// Yield to the active IME composition or higher-level modifier shortcut (`⌘↩`, `⌃↩`).
    case deferToIME
}

/// Cross-platform pure policy distinguishing physical external-keyboard Return from on-screen
/// floating/docked soft-keyboard Return on iPadOS when `returnKeySends == true`.
public enum HCComposerHardwareReturnPolicy {
    public static func resolve(
        returnKeySends: Bool,
        isSoftwareKeyboardVisible: Bool,
        completionNavigationActive: Bool,
        source: HCComposerReturnSource,
        hasMarkedText: Bool,
        insertsLiteralNewline: Bool,
        shiftPressed: Bool = false,
        optionPressed: Bool = false,
        commandPressed: Bool = false,
        controlPressed: Bool = false
    ) -> HCComposerHardwareReturnDecision {
        if hasMarkedText { return .deferToIME }
        if insertsLiteralNewline { return .insertNewline }
        if shiftPressed || optionPressed { return .insertNewline }
        if commandPressed || controlPressed { return .deferToIME }
        switch source {
        case .hardwareKey:
            if completionNavigationActive || returnKeySends {
                return .sendOrComplete
            }
            return .insertNewline
        case .textInsertion:
            if completionNavigationActive {
                return .sendOrComplete
            }
            if returnKeySends && !isSoftwareKeyboardVisible {
                return .sendOrComplete
            }
            return .insertNewline
        }
    }
}

