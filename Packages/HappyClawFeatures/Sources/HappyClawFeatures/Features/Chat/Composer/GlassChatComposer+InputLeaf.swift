import SwiftUI
import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit
#if canImport(UIKit)
import UIKit
#if canImport(GameController)
import GameController
#endif
#elseif canImport(AppKit)
import AppKit
#endif

/// Isolated text-input leaf for `GlassChatComposer`.
///
/// Reading `scene.composerText` strictly inside this leaf keeps per-keystroke `@Observable`
/// invalidations out of outer `GlassChatComposer.body`, which only subscribes to quantized
/// `scene.composerDraftBoundaries`.
struct ComposerTextInputLeaf: View {
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Binding var isComposerFocused: Bool
    @Binding var composerCaretSelection: HCComposerCaretSelection
    @Binding var autocompleteSelection: Int
    @Binding var dismissedAutocompleteKey: String?
    @Binding var showPageEditor: Bool

    let streaming: Bool
    let stopping: Bool
    let canSend: Bool
    let isCapsule: Bool
    let offersPageEditor: Bool
    let textLineLimit: ClosedRange<Int>
    let textMinHeight: CGFloat
    let canNavigateAutocomplete: Bool
    let showsAutocompleteOverlay: Bool
    let escapeCommandActive: Bool
    let selectionResetGeneration: UInt64

    #if canImport(UIKit)
    let compositionCommitter: HCComposerCompositionCommitter
    let isSoftwareKeyboardVisible: Bool
    @State private var hardwareKeyboardConnected = HCComposerFocusPolicy.hardwareKeyboardAttached
    @State private var anySoftwareKeyboardVisible = false
    @State private var pasteGuard = HCComposerTextPasteGuard()
    #else
    @FocusState.Binding var textFieldFocused: Bool
    let onSyncMacCaretSelection: (String, NSTextView?) -> Void
    let hasMacMarkedText: () -> Bool
    #endif

    let onReturn: (Bool, Bool) -> Bool
    let onMoveCompletion: (Int) -> KeyPress.Result
    let onDismissCompletion: () -> Bool
    let onImagePaste: () -> Bool
    let onKeyboardShortcut: (HCComposerKeyboardShortcutPolicy.Key, Bool) -> Bool
    let onTriggerSendDraft: () -> Void
    let onApplyCompletion: () -> Bool

    var body: some View {
        @Bindable var bindableScene = scene
        fieldView(text: $bindableScene.composerText)
            .onChange(of: scene.composerText) { oldValue, newValue in
                if oldValue != newValue {
                    HCStreamPacer.noteTyping()
                }
                autocompleteSelection = 0
                if !HCComposerAutocompleteTrigger.containsTriggerCandidate(newValue) {
                    if composerCaretSelection != .endOfText {
                        composerCaretSelection = .endOfText
                    }
                }
                let nextDismissed = ComposerAutocompletePolicy.dismissedKey(
                    afterTextChange: newValue,
                    selection: composerCaretSelection,
                    current: dismissedAutocompleteKey
                )
                if dismissedAutocompleteKey != nextDismissed {
                    dismissedAutocompleteKey = nextDismissed
                }
                scene.voiceDictation.handleComposerTextChanged(from: oldValue, to: newValue)
                if scene.voiceDictation.errorMessage != nil,
                   newValue.count > oldValue.count,
                   scene.voiceDictation.state == .idle {
                    scene.voiceDictation.dismissError()
                }
            }
    }

    @ViewBuilder
    private func fieldView(text: Binding<String>) -> some View {
        #if canImport(UIKit)
        let effectiveSoftwareKeyboardVisible = isSoftwareKeyboardVisible || anySoftwareKeyboardVisible
        // Pass hardware-Return send capability independent of floating soft-keyboard visibility:
        // `HCComposerTextView` distinguishes physical hardware Return (`pressesBegan` / `UIKeyCommand`)
        // from soft-keyboard Return (`shouldChangeTextIn`) using `isSoftwareKeyboardVisible`.
        let uiKitHardwareReturnSends = HCWindowCommandPolicy.shouldReturnKeySendOnUIKit(
            hardwareKeyboardAttached: hardwareKeyboardConnected,
            isSoftwareKeyboardVisible: false,
            isHandlingPaste: pasteGuard.isHandlingPaste,
            returnKeySendsMessage: scene.environment.preferences.appearance.returnKeySendsMessage
        )
        HCComposerTextView(
            text: text,
            isFocused: $isComposerFocused,
            placeholder: HCComposerPlaceholder.text(streaming: streaming, steer: scene.composerFollowUpMode == .steer),
            lineLimit: textLineLimit.upperBound,
            minHeight: isCapsule ? HCComposerMetrics.capsuleFieldHeight : textMinHeight,
            centersSingleLine: isCapsule,
            contentInsets: {
                let i = HCComposerLayoutPolicy.composerTextInsets
                let reserve = !isCapsule && offersPageEditor ? HCComposerPagePolicy.reservedTrailing : 0
                return UIEdgeInsets(top: i.top, left: i.leading, bottom: i.bottom, right: i.trailing + reserve)
            }(),
            textColor: palette.textPrimary,
            placeholderColor: palette.textSecondary,
            returnKeySends: uiKitHardwareReturnSends,
            isSoftwareKeyboardVisible: effectiveSoftwareKeyboardVisible,
            completionNavigationActive: canNavigateAutocomplete,
            completionDismissActive: showsAutocompleteOverlay,
            onReturn: { onReturn(pasteGuard.isHandlingPaste, isSoftwareKeyboardVisible || anySoftwareKeyboardVisible) },
            onHardwareReturn: { onReturn(pasteGuard.isHandlingPaste, false) },
            onMoveCompletion: { _ = onMoveCompletion($0) },
            onDismissCompletion: { _ = onDismissCompletion() },
            onLargePaste: { pasted in
                withAnimation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion)) {
                    scene.addPastedTextBlock(pasted)
                }
            },
            onImagePaste: onImagePaste,
            compositionCommitter: compositionCommitter,
            escapeCommandActive: escapeCommandActive,
            onCommandReturn: { _ = onKeyboardShortcut(.commandReturn, false) },
            onCommandShiftReturn: { _ = onKeyboardShortcut(.commandShiftReturn, false) },
            onTabCompletion: { _ = onKeyboardShortcut(.tab, false) },
            onEscape: { _ = onKeyboardShortcut(.escape, false) },
            onSelectionChange: { selection in
                if composerCaretSelection != selection {
                    composerCaretSelection = selection
                }
            },
            selectionResetGeneration: selectionResetGeneration
        )
        .onAppear {
            hardwareKeyboardConnected = HCComposerFocusPolicy.hardwareKeyboardAttached
            pasteGuard.attach(to: compositionCommitter.view)
            if let window = compositionCommitter.view?.window {
                scene.hostWindow = window
            }
        }
        .onChange(of: isComposerFocused) { _, focused in
            if focused {
                pasteGuard.attach(to: compositionCommitter.view)
            }
            if let window = compositionCommitter.view?.window {
                scene.hostWindow = window
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            guard let rawFrame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
                  let screenBounds = compositionCommitter.view?.window?.screen.bounds else {
                return
            }
            let visible = HCWindowCommandPolicy.isAnySoftwareKeyboardVisible(
                endFrame: rawFrame,
                screenBounds: screenBounds
            )
            if anySoftwareKeyboardVisible != visible {
                anySoftwareKeyboardVisible = visible
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            if anySoftwareKeyboardVisible {
                anySoftwareKeyboardVisible = false
            }
        }
        #if canImport(GameController)
        .onReceive(NotificationCenter.default.publisher(for: .GCKeyboardDidConnect)) { _ in
            hardwareKeyboardConnected = HCComposerFocusPolicy.hardwareKeyboardAttached
        }
        .onReceive(NotificationCenter.default.publisher(for: .GCKeyboardDidDisconnect)) { _ in
            hardwareKeyboardConnected = HCComposerFocusPolicy.hardwareKeyboardAttached
        }
        #endif
        .overlay(alignment: .topTrailing) {
            if !isCapsule, offersPageEditor {
                Button {
                    HCHaptics.light()
                    showPageEditor = true
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .hcScaledFont(size: 14, weight: .semibold)
                        .foregroundStyle(palette.textSecondary)
                        .frame(width: HCComposerHitTarget.minimum, height: HCComposerHitTarget.minimum)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.top, -2)
                .accessibilityLabel("全屏编辑")
                .transition(.opacity)
            }
        }
        #elseif canImport(AppKit)
        let reservedTrailing: CGFloat = (!isCapsule && offersPageEditor) ? HCComposerPagePolicy.reservedTrailing : 0
        HCComposerMacTextView(
            text: text,
            isFocused: $isComposerFocused,
            placeholder: HCComposerPlaceholder.text(streaming: streaming, steer: scene.composerFollowUpMode == .steer),
            lineLimit: textLineLimit.upperBound,
            minHeight: isCapsule ? HCComposerMetrics.capsuleFieldHeight : textMinHeight,
            trailingInset: reservedTrailing,
            textColor: palette.textPrimary,
            placeholderColor: palette.textSecondary,
            returnKeySendsMessage: scene.environment.preferences.appearance.returnKeySendsMessage,
            canSend: canSend,
            isSending: scene.isSending,
            completionNavigationActive: canNavigateAutocomplete,
            completionDismissActive: showsAutocompleteOverlay,
            escapeCommandActive: escapeCommandActive,
            onApplyCompletion: onApplyCompletion,
            onTriggerSendDraft: onTriggerSendDraft,
            onMoveCompletion: onMoveCompletion,
            onKeyboardShortcut: onKeyboardShortcut,
            onLargePaste: { pasted in
                withAnimation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion)) {
                    scene.addPastedTextBlock(pasted)
                }
            },
            onImagePaste: onImagePaste,
            onSelectionChange: { selection in
                if composerCaretSelection != selection {
                    composerCaretSelection = selection
                }
            },
            selectionResetGeneration: selectionResetGeneration
        )
        .onChange(of: isComposerFocused) { _, value in
            if textFieldFocused != value { textFieldFocused = value }
        }
        .overlay(alignment: .topTrailing) {
            if !isCapsule, offersPageEditor {
                Button {
                    HCHaptics.light()
                    showPageEditor = true
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .hcScaledFont(size: 13, weight: .semibold)
                        .foregroundStyle(palette.textSecondary)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("全屏编辑")
                .accessibilityLabel("全屏编辑")
                .transition(.opacity)
            }
        }
        #endif
    }
}

#if canImport(UIKit)
/// Intercepts `UITextView` paste operations via `UITextPasteDelegate` so pasting literal text
/// (including a single `"\n"`) inserts directly into the document without invoking
/// `textView(_:shouldChangeTextIn:replacementText:)` / `onReturn` and accidentally submitting
/// a sendable draft when a hardware keyboard is connected.
@MainActor
private final class HCComposerTextPasteGuard: NSObject, UITextPasteDelegate {
    private(set) var isHandlingPaste = false

    func attach(to textView: UITextView?) {
        guard let textView, textView.pasteDelegate !== self else { return }
        textView.pasteDelegate = self
    }

    func textPasteConfigurationSupporting(
        _ textPasteConfigurationSupporting: any UITextPasteConfigurationSupporting,
        transform item: any UITextPasteItem
    ) {
        isHandlingPaste = true
        DispatchQueue.main.async { [weak self] in
            self?.isHandlingPaste = false
        }
        item.setDefaultResult()
    }

    func textPasteConfigurationSupporting(
        _ textPasteConfigurationSupporting: any UITextPasteConfigurationSupporting,
        performPasteOf attributedString: NSAttributedString,
        to textRange: UITextRange
    ) -> UITextRange {
        isHandlingPaste = true
        defer { isHandlingPaste = false }
        guard let textView = textPasteConfigurationSupporting as? UITextView else {
            return textRange
        }
        textView.replace(textRange, withText: attributedString.string)
        return textView.selectedTextRange ?? textRange
    }
}
#endif
