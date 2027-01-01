#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit
import HappyClawChatUI
import HappyClawCore
import SwiftUI

/// Pure paste interception policy for `HCComposerMacTextView`.
enum HCComposerMacPasteDecision: Equatable, Sendable {
    case imagePaste
    case largeText(String)
    case plainText

    static func decide(hasImageContent: Bool, plainString: String?) -> Self {
        if hasImageContent { return .imagePaste }
        if let plainString, HCComposerPastePolicy.shouldCollapse(plainString) {
            return .largeText(plainString)
        }
        return .plainText
    }
}

/// Pure key-dispatch decision for `HCComposerMacTextView` (key codes from `NSEvent`).
enum HCComposerMacKeyAction: Equatable, Sendable {
    case passThrough
    case consumeNoOp
    case insertNewline
    case applyCompletionOrSend
    case commandReturn
    case commandShiftReturn
    case moveCompletion(Int)
    case tabCompletion
    case escape

    static let returnKeyCode: UInt16 = 36
    static let keypadEnterKeyCode: UInt16 = 76
    static let tabKeyCode: UInt16 = 48
    static let escapeKeyCode: UInt16 = 53
    static let downArrowKeyCode: UInt16 = 125
    static let upArrowKeyCode: UInt16 = 126

    static func resolve(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        hasMarkedText: Bool,
        returnKeySendsMessage: Bool,
        canSend: Bool,
        isSending: Bool,
        completionNavigationActive: Bool,
        completionDismissActive: Bool,
        escapeCommandActive: Bool
    ) -> Self {
        // Active IME composition always owns keystrokes so CJK/Japanese/Korean input stays native.
        guard !hasMarkedText else { return .passThrough }

        let relevant = modifiers.intersection([.command, .shift, .option, .control])
        switch keyCode {
        case returnKeyCode, keypadEnterKeyCode:
            if relevant.contains(.command) {
                return relevant.contains(.shift) ? .commandShiftReturn : .commandReturn
            }
            if relevant.contains(.control) {
                return .passThrough
            }
            if relevant.isEmpty, completionNavigationActive {
                return .applyCompletionOrSend
            }
            switch HCComposerReturnPolicy.macReturnAction(
                returnKeySendsMessage: returnKeySendsMessage,
                shiftPressed: relevant.contains(.shift),
                optionPressed: relevant.contains(.option),
                hasMarkedText: false,
                canSend: canSend,
                isSending: isSending
            ) {
            case .send:
                return .applyCompletionOrSend
            case .insertNewline:
                return .insertNewline
            case .ignore:
                return returnKeySendsMessage ? .consumeNoOp : .passThrough
            }
        case upArrowKeyCode:
            return (relevant.isEmpty && completionNavigationActive) ? .moveCompletion(-1) : .passThrough
        case downArrowKeyCode:
            return (relevant.isEmpty && completionNavigationActive) ? .moveCompletion(1) : .passThrough
        case tabKeyCode:
            return (relevant.isEmpty && completionNavigationActive) ? .tabCompletion : .passThrough
        case escapeKeyCode:
            return (relevant.isEmpty && (escapeCommandActive || completionDismissActive)) ? .escape : .passThrough
        default:
            return .passThrough
        }
    }
}

/// Native macOS AppKit `NSTextView` composer input (D3-06), aligned with iOS `HCComposerTextView`.
///
/// - Intercepts image pastes (`onImagePaste`) and oversized text pastes (`onLargePaste`) to
///   produce folded paste capsules instead of stuffing megabytes into the text view.
/// - Synchronously tracks IME composition (`hasMarkedText()`), caret selection (`onSelectionChange`),
///   and Return / Shift+Return / Option+Return / Cmd+Return / Cmd+Shift+Return / Tab / Arrow / Esc.
/// - Uses `HCComposerTextMeasurement` (bounded LRU + O(1) overflow short-circuit) for sizing.
struct HCComposerMacTextView: NSViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    var placeholder: String
    var lineLimit: Int
    var minHeight: CGFloat
    /// Extra trailing inset reserved for the full-page editor button when visible.
    var trailingInset: CGFloat = 0
    var textColor: Color
    var placeholderColor: Color
    var returnKeySendsMessage: Bool
    var canSend: Bool
    var isSending: Bool
    var completionNavigationActive: Bool
    var completionDismissActive: Bool = false
    var escapeCommandActive: Bool = false
    var onApplyCompletion: () -> Bool
    var onTriggerSendDraft: () -> Void
    var onMoveCompletion: (Int) -> KeyPress.Result
    var onKeyboardShortcut: (HCComposerKeyboardShortcutPolicy.Key, Bool) -> Bool
    var onLargePaste: (String) -> Void
    var onImagePaste: () -> Bool
    var onSelectionChange: ((HCComposerCaretSelection) -> Void)? = nil
    var selectionResetGeneration: UInt64 = 0

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> HCComposerMacScrollView {
        let scrollView = HCComposerMacScrollView()
        let textView = scrollView.composerTextView
        textView.delegate = context.coordinator
        textView.coordinator = context.coordinator
        textView.string = text
        context.coordinator.lastSyncedText = text
        context.coordinator.applyAppearance(to: scrollView)
        return scrollView
    }

    func updateNSView(_ scrollView: HCComposerMacScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        if !isFocused { coordinator.pendingEndEditingSync = false }
        let textView = scrollView.composerTextView

        var didApplyExternalText = false
        switch HCComposerIMEPolicy.externalUpdate(
            boundText: text,
            fieldText: textView.string,
            lastSyncedText: coordinator.lastSyncedText,
            hasMarkedText: textView.hasMarkedText()
        ) {
        case .keep:
            break
        case let .apply(discardComposition):
            coordinator.isApplyingExternalText = true
            if discardComposition {
                textView.unmarkText()
                textView.inputContext?.discardMarkedText()
            }
            textView.string = text
            coordinator.isApplyingExternalText = false
            didApplyExternalText = true
        }
        coordinator.lastSyncedText = text

        if didApplyExternalText || coordinator.lastSelectionResetGeneration != selectionResetGeneration {
            if coordinator.lastSelectionResetGeneration != selectionResetGeneration {
                coordinator.lastSelectionResetGeneration = selectionResetGeneration
                coordinator.lastReportedSelection = .endOfText
            }
            coordinator.syncSelectionIfNeeded(textView)
        }

        coordinator.applyAppearance(to: scrollView)
        coordinator.requestFocusSync(textView)
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView scrollView: HCComposerMacScrollView,
        context: Context
    ) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        let textView = scrollView.composerTextView
        let font = textView.font ?? NSFont.preferredFont(forTextStyle: .body)
        let lineHeight = Self.lineHeight(for: font)
        let verticalInset: CGFloat = 2
        let availableTextWidth = max(24, width - trailingInset)
        let (height, shouldScroll) = context.coordinator.measurement.resolvedHeight(
            text: textView.string,
            width: availableTextWidth,
            lineHeight: lineHeight,
            minHeight: minHeight,
            lineLimit: lineLimit,
            font: font.fontName,
            pointSize: font.pointSize,
            insets: [verticalInset, 0, verticalInset, trailingInset],
            verticalInset: verticalInset
        ) {
            Self.measureFittingHeight(
                textView: textView,
                textWidth: HCComposerTextMeasurement.quantizedWidth(availableTextWidth),
                verticalInset: verticalInset,
                lineHeight: lineHeight
            )
        }
        scrollView.setVerticalScrollingEnabled(shouldScroll)
        return CGSize(width: width, height: height)
    }

    static func lineHeight(for font: NSFont) -> CGFloat {
        ceil(font.ascender - font.descender + font.leading)
    }

    private static func measureFittingHeight(
        textView: HCComposerNSTextView,
        textWidth: CGFloat,
        verticalInset: CGFloat,
        lineHeight: CGFloat
    ) -> CGFloat {
        guard let container = textView.textContainer, let layoutManager = textView.layoutManager else {
            return lineHeight + verticalInset * 2
        }
        let previousSize = container.containerSize
        let previousTracks = container.widthTracksTextView
        container.widthTracksTextView = false
        container.containerSize = NSSize(width: textWidth, height: .greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: container)
        let used = layoutManager.usedRect(for: container)
        container.containerSize = previousSize
        container.widthTracksTextView = previousTracks
        let contentHeight = max(lineHeight, ceil(used.height))
        return contentHeight + verticalInset * 2
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: HCComposerMacTextView
        var measurement = HCComposerTextMeasurement()
        var lastSyncedText = ""
        var isApplyingExternalText = false
        var lastReportedSelection: HCComposerCaretSelection = .endOfText
        var lastSelectionResetGeneration: UInt64 = 0
        var appliedTextColor: Color?
        var appliedPlaceholderColor: Color?
        var appliedTrailingInset: CGFloat = -1
        var pendingEndEditingSync = false
        private var endEditingGeneration: UInt64 = 0
        private var focusSyncScheduled = false
        private var focusTransitionGeneration: UInt64 = 0

        init(_ parent: HCComposerMacTextView) {
            self.parent = parent
        }

        func applyAppearance(to scrollView: HCComposerMacScrollView) {
            let textView = scrollView.composerTextView
            if appliedTextColor != parent.textColor {
                let nsColor = NSColor(parent.textColor)
                textView.textColor = nsColor
                textView.insertionPointColor = nsColor
                appliedTextColor = parent.textColor
            }
            if textView.placeholderString != parent.placeholder {
                textView.placeholderString = parent.placeholder
                textView.needsDisplay = true
            }
            if appliedPlaceholderColor != parent.placeholderColor {
                textView.placeholderColor = NSColor(parent.placeholderColor)
                appliedPlaceholderColor = parent.placeholderColor
                textView.needsDisplay = true
            }
            if abs(appliedTrailingInset - parent.trailingInset) >= 0.5 {
                appliedTrailingInset = parent.trailingInset
                scrollView.updateTrailingInset(parent.trailingInset)
            }
            if textView.accessibilityLabel() != parent.placeholder {
                textView.setAccessibilityLabel(parent.placeholder)
            }
            updatePlaceholderVisibility(in: scrollView)
        }

        func updatePlaceholderVisibility(in scrollView: HCComposerMacScrollView) {
            let hidden = HCComposerFocusPolicy.hidesPlaceholder(
                boundText: parent.text,
                fieldText: scrollView.composerTextView.string
            )
            if scrollView.composerTextView.hidesPlaceholder != hidden {
                scrollView.composerTextView.hidesPlaceholder = hidden
                scrollView.composerTextView.needsDisplay = true
            }
        }

        func cancelPendingFocusTransitions() {
            focusTransitionGeneration &+= 1
            focusSyncScheduled = false
        }

        func requestFocusSync(_ textView: HCComposerNSTextView) {
            let isFirstResponder = textView.window?.firstResponder === textView
            guard !focusSyncScheduled,
                  HCComposerFocusPolicy.needsSync(
                      wantsFocus: parent.isFocused,
                      isFirstResponder: isFirstResponder,
                      inWindow: textView.window != nil,
                      wantsScroll: nil,
                      isScrollEnabled: false,
                      pendingEndEditingSync: pendingEndEditingSync
                  ) else { return }
            focusSyncScheduled = true
            focusTransitionGeneration &+= 1
            let generation = focusTransitionGeneration
            RunLoop.main.perform(inModes: [.common]) { [weak self, weak textView] in
                MainActor.assumeIsolated {
                    guard let self, self.focusTransitionGeneration == generation else { return }
                    self.focusSyncScheduled = false
                    guard let textView, let window = textView.window else { return }
                    let currentlyFocused = window.firstResponder === textView
                    if self.parent.isFocused, !self.pendingEndEditingSync, !currentlyFocused {
                        window.makeFirstResponder(textView)
                    } else if !self.parent.isFocused, currentlyFocused {
                        window.makeFirstResponder(nil)
                    }
                }
            }
        }

        func didBeginEditing(_ textView: HCComposerNSTextView) {
            cancelPendingFocusTransitions()
            endEditingGeneration &+= 1
            pendingEndEditingSync = false
            if !parent.isFocused { parent.isFocused = true }
            syncSelectionIfNeeded(textView)
        }

        func didEndEditing(_ textView: HCComposerNSTextView) {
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
                        if let textView { self.requestFocusSync(textView) }
                    }
                }
            } else {
                pendingEndEditingSync = false
            }
        }

        func commitMarkedTextIfNeeded(_ textView: HCComposerNSTextView) {
            let hadMarked = textView.hasMarkedText()
            if hadMarked {
                textView.unmarkText()
                textView.inputContext?.discardMarkedText()
            }
            if hadMarked || textView.string != parent.text {
                lastSyncedText = textView.string
                if parent.text != textView.string {
                    parent.text = textView.string
                }
                syncSelectionIfNeeded(textView)
            }
        }

        func textDidChange(_ notification: Notification) {
            guard !isApplyingExternalText, let textView = notification.object as? HCComposerNSTextView else { return }
            lastSyncedText = textView.string
            if parent.text != textView.string {
                parent.text = textView.string
            }
            syncSelectionIfNeeded(textView)
            if let scrollView = textView.enclosingScrollView as? HCComposerMacScrollView {
                updatePlaceholderVisibility(in: scrollView)
                if scrollView.scrollsVertically {
                    textView.scrollRangeToVisible(textView.selectedRange())
                }
            }
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard !isApplyingExternalText, let textView = notification.object as? HCComposerNSTextView else { return }
            syncSelectionIfNeeded(textView)
        }

        func syncSelectionIfNeeded(_ textView: HCComposerNSTextView) {
            let text = textView.string
            let nextSelection: HCComposerCaretSelection
            if HCComposerAutocompleteTrigger.containsTriggerCandidate(text) {
                let selection = textView.selectedRange()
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
    }
}

/// Scroll container for `HCComposerNSTextView` with non-scrolling pass-through while the draft
/// fits within `lineLimit` lines.
final class HCComposerMacScrollView: NSScrollView {
    let composerTextView = HCComposerNSTextView()

    private(set) var scrollsVertically = false
    private var trailingInset: CGFloat = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        drawsBackground = false
        borderType = .noBorder
        hasVerticalScroller = false
        hasHorizontalScroller = false
        autohidesScrollers = true
        automaticallyAdjustsContentInsets = false
        contentView.drawsBackground = false

        composerTextView.font = NSFont.preferredFont(forTextStyle: .body)
        composerTextView.isRichText = false
        composerTextView.importsGraphics = false
        composerTextView.allowsUndo = true
        composerTextView.isAutomaticQuoteSubstitutionEnabled = false
        composerTextView.isAutomaticDashSubstitutionEnabled = false
        composerTextView.drawsBackground = false
        composerTextView.isHorizontallyResizable = false
        composerTextView.isVerticallyResizable = true
        composerTextView.autoresizingMask = [.width]
        composerTextView.minSize = NSSize(width: 0, height: 0)
        composerTextView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        composerTextView.textContainerInset = NSSize(width: 0, height: 2)
        composerTextView.textContainer?.lineFragmentPadding = 0
        composerTextView.textContainer?.widthTracksTextView = false
        composerTextView.setAccessibilityIdentifier("chat-composer-input")

        documentView = composerTextView
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func updateTrailingInset(_ inset: CGFloat) {
        trailingInset = max(0, inset)
        syncTextContainerWidth()
        composerTextView.needsDisplay = true
    }

    func setVerticalScrollingEnabled(_ enabled: Bool) {
        guard scrollsVertically != enabled else { return }
        scrollsVertically = enabled
        hasVerticalScroller = enabled
        if !enabled {
            contentView.setBoundsOrigin(.zero)
        }
    }

    override func layout() {
        super.layout()
        syncTextContainerWidth()
    }

    private func syncTextContainerWidth() {
        let contentWidth = max(24, contentView.bounds.width - trailingInset)
        if let container = composerTextView.textContainer,
           abs(container.containerSize.width - contentWidth) >= 0.5 {
            container.containerSize = NSSize(width: contentWidth, height: .greatestFiniteMagnitude)
        }
        let targetTextWidth = max(24, contentView.bounds.width)
        let targetTextHeight = max(composerTextView.frame.height, contentView.bounds.height)
        if abs(composerTextView.frame.width - targetTextWidth) >= 0.5
            || abs(composerTextView.frame.height - targetTextHeight) >= 0.5 {
            composerTextView.setFrameSize(NSSize(width: targetTextWidth, height: targetTextHeight))
            composerTextView.needsDisplay = true
        }
    }

    override func scrollWheel(with event: NSEvent) {
        if scrollsVertically {
            super.scrollWheel(with: event)
        } else {
            nextResponder?.scrollWheel(with: event)
        }
    }
}

/// Custom `NSTextView` backing `HCComposerMacTextView`.
final class HCComposerNSTextView: NSTextView {
    weak var coordinator: HCComposerMacTextView.Coordinator?
    var placeholderString: String = ""
    var placeholderColor: NSColor = .secondaryLabelColor
    var hidesPlaceholder: Bool = false

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard !hidesPlaceholder, string.isEmpty, !hasMarkedText(), !placeholderString.isEmpty else { return }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font ?? NSFont.preferredFont(forTextStyle: .body),
            .foregroundColor: placeholderColor,
        ]
        let inset = textContainerInset
        let padding = textContainer?.lineFragmentPadding ?? 0
        let origin = NSPoint(x: inset.width + padding, y: inset.height)
        let containerWidth = textContainer?.containerSize.width ?? bounds.width
        let maxWidth = max(0, min(bounds.width - origin.x, containerWidth - padding * 2))
        let maxHeight = max(0, bounds.height - inset.height * 2)
        guard maxWidth > 1, maxHeight > 1 else { return }
        let rect = NSRect(x: origin.x, y: origin.y, width: maxWidth, height: maxHeight)
        (placeholderString as NSString).draw(
            with: rect,
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: attrs
        )
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            coordinator?.requestFocusSync(self)
        }
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            coordinator?.didBeginEditing(self)
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            coordinator?.didEndEditing(self)
        }
        return resigned
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        let isPasteAction = item.action == #selector(paste(_:)) || item.action == #selector(pasteAsPlainText(_:))
        return Self.validatesPasteAction(
            isPasteSelector: isPasteAction,
            isEditable: isEditable,
            hasImageContent: isPasteAction && isEditable ? HCPasteboardImageReader.hasImageContent : false,
            superResult: super.validateUserInterfaceItem(item)
        )
    }

    /// Testable menu/shortcut validation helper: because `HCComposerNSTextView` disables rich text
    /// and inline graphics (`isRichText = false`, `importsGraphics = false`), AppKit would disable
    /// Edit → Paste (`⌘V`) on image-only pasteboards unless image content explicitly enables it.
    static func validatesPasteAction(
        isPasteSelector: Bool,
        isEditable: Bool,
        hasImageContent: Bool,
        superResult: Bool
    ) -> Bool {
        if isPasteSelector, isEditable, hasImageContent {
            return true
        }
        return superResult
    }

    override func paste(_ sender: Any?) {
        handlePaste(
            hasImageContent: HCPasteboardImageReader.hasImageContent,
            plainString: NSPasteboard.general.string(forType: .string)
        ) {
            super.pasteAsPlainText(sender)
        }
    }

    override func pasteAsPlainText(_ sender: Any?) {
        handlePaste(
            hasImageContent: HCPasteboardImageReader.hasImageContent,
            plainString: NSPasteboard.general.string(forType: .string)
        ) {
            super.pasteAsPlainText(sender)
        }
    }

    /// Testable paste entrypoint: intercepts pasteboard images and oversized text pastes before
    /// falling back to plain-text insertion.
    @discardableResult
    func handlePaste(
        hasImageContent: Bool,
        plainString: String?,
        fallback: () -> Void
    ) -> HCComposerMacPasteDecision {
        let decision = HCComposerMacPasteDecision.decide(
            hasImageContent: hasImageContent,
            plainString: plainString
        )
        switch decision {
        case .imagePaste:
            if coordinator?.parent.onImagePaste() == true {
                return .imagePaste
            }
            if let plainString, HCComposerPastePolicy.shouldCollapse(plainString) {
                coordinator?.parent.onLargePaste(plainString)
                return .largeText(plainString)
            }
            fallback()
            return .plainText
        case let .largeText(large):
            coordinator?.parent.onLargePaste(large)
            return .largeText(large)
        case .plainText:
            fallback()
            return .plainText
        }
    }

    override func keyDown(with event: NSEvent) {
        guard let coordinator else {
            super.keyDown(with: event)
            return
        }
        let action = HCComposerMacKeyAction.resolve(
            keyCode: event.keyCode,
            modifiers: event.modifierFlags,
            hasMarkedText: hasMarkedText(),
            returnKeySendsMessage: coordinator.parent.returnKeySendsMessage,
            canSend: coordinator.parent.canSend,
            isSending: coordinator.parent.isSending,
            completionNavigationActive: coordinator.parent.completionNavigationActive,
            completionDismissActive: coordinator.parent.completionDismissActive,
            escapeCommandActive: coordinator.parent.escapeCommandActive
        )
        switch action {
        case .passThrough:
            super.keyDown(with: event)
        case .consumeNoOp:
            return
        case .insertNewline:
            insertNewlineIgnoringFieldEditor(nil)
        case .applyCompletionOrSend:
            coordinator.commitMarkedTextIfNeeded(self)
            coordinator.syncSelectionIfNeeded(self)
            if coordinator.parent.onApplyCompletion() { return }
            guard coordinator.parent.returnKeySendsMessage,
                  coordinator.parent.canSend,
                  !coordinator.parent.isSending else { return }
            coordinator.parent.onTriggerSendDraft()
        case .commandReturn:
            coordinator.commitMarkedTextIfNeeded(self)
            _ = coordinator.parent.onKeyboardShortcut(.commandReturn, false)
        case .commandShiftReturn:
            coordinator.commitMarkedTextIfNeeded(self)
            _ = coordinator.parent.onKeyboardShortcut(.commandShiftReturn, false)
        case let .moveCompletion(delta):
            coordinator.syncSelectionIfNeeded(self)
            if coordinator.parent.onMoveCompletion(delta) == .ignored {
                super.keyDown(with: event)
            }
        case .tabCompletion:
            coordinator.syncSelectionIfNeeded(self)
            if !coordinator.parent.onKeyboardShortcut(.tab, false) {
                super.keyDown(with: event)
            }
        case .escape:
            coordinator.syncSelectionIfNeeded(self)
            if !coordinator.parent.onKeyboardShortcut(.escape, false) {
                super.keyDown(with: event)
            }
        }
    }
}
#endif
