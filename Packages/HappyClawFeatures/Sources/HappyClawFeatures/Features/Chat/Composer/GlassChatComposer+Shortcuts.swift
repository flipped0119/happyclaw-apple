import SwiftUI
import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit
#if canImport(AppKit)
import AppKit
#endif

extension GlassChatComposer {
    // MARK: - Caret-Aware Autocomplete

    var activeAutocompleteTrigger: ComposerAutocompleteTrigger? {
        let raw = ComposerAutocompleteTrigger.detect(
            in: scene.composerText,
            selection: composerCaretSelection
        )
        return ComposerAutocompletePolicy.isVisible(
            trigger: raw,
            dismissedKey: dismissedAutocompleteKey,
            isComposerFocused: isComposerFocused.wrappedValue
        ) ? raw : nil
    }

    func moveCompletion(_ offset: Int) -> KeyPress.Result {
        let trigger = activeAutocompleteTrigger
        let options = ComposerAutocompleteOverlay.choices(trigger: trigger, store: store, scene: scene)
        guard ComposerAutocompletePolicy.canNavigateChoices(trigger: trigger, optionsCount: options.count) else {
            return .ignored
        }
        autocompleteSelection = HCKeyboardSelection.move(autocompleteSelection, by: offset, count: options.count)
        HCHaptics.selection()
        return .handled
    }

    func dismissCompletion(hasMarkedText: Bool = false) -> Bool {
        let trigger = activeAutocompleteTrigger
        let optionsCount = ComposerAutocompleteOverlay.choices(trigger: trigger, store: store, scene: scene).count
        guard let trigger,
              ComposerAutocompletePolicy.canDismissWithEscape(
                trigger: trigger,
                optionsCount: optionsCount,
                hasMarkedText: hasMarkedText
              ) else {
            return false
        }
        dismissedAutocompleteKey = trigger.dismissKey
        HCHaptics.light()
        return true
    }

    func applyCompletion() -> Bool {
        guard let trigger = activeAutocompleteTrigger else { return false }
        let options = ComposerAutocompleteOverlay.choices(trigger: trigger, store: store, scene: scene)
        guard options.indices.contains(autocompleteSelection) else { return false }
        HCHaptics.light()
        return applyAutocompleteReplacement(options[autocompleteSelection].replacement, range: trigger.range)
    }

    @discardableResult
    func applyAutocompleteReplacement(_ replacement: String, range: Range<String.Index>) -> Bool {
        guard let applied = ComposerAutocompleteTrigger.applying(
            replacement: replacement,
            to: scene.composerText,
            range: range
        ) else {
            return false
        }
        #if canImport(UIKit)
        compositionCommitter.pendingSelectionUTF16Offset = applied.cursorUTF16Offset
        composerCaretSelection = HCComposerAutocompleteTrigger.containsTriggerCandidate(applied.text)
            ? .caret(utf16Offset: applied.cursorUTF16Offset)
            : .endOfText
        #else
        composerCaretSelection = .endOfText
        #endif
        scene.composerText = applied.text
        dismissedAutocompleteKey = nil
        #if canImport(AppKit)
        let targetOffset = applied.cursorUTF16Offset
        Task { @MainActor in
            guard let textView = NSApp.keyWindow?.firstResponder as? NSTextView else { return }
            let clamped = min(max(0, targetOffset), (textView.string as NSString).length)
            textView.setSelectedRange(NSRange(location: clamped, length: 0))
            if HCComposerAutocompleteTrigger.containsTriggerCandidate(textView.string) {
                composerCaretSelection = .caret(utf16Offset: clamped)
            }
        }
        #endif
        return true
    }

    // MARK: - Unified Hardware Keyboard Shortcut Dispatch

    func shortcutContext(
        hasMarkedText: Bool,
        canSend: Bool,
        streaming: Bool,
        stopping: Bool
    ) -> HCComposerKeyboardShortcutPolicy.Context {
        let trigger = activeAutocompleteTrigger
        let optionsCount = trigger.map {
            ComposerAutocompleteOverlay.choices(trigger: $0, store: store, scene: scene).count
        } ?? 0
        return HCComposerKeyboardShortcutPolicy.Context(
            hasMarkedText: hasMarkedText,
            canSend: canSend,
            isSending: scene.isSending,
            isStreaming: streaming,
            isStopping: stopping,
            showsAutocompleteOverlay: ComposerAutocompletePolicy.rendersOverlay(
                trigger: trigger,
                optionsCount: optionsCount
            ),
            canApplyCompletion: ComposerAutocompletePolicy.canNavigateChoices(
                trigger: trigger,
                optionsCount: optionsCount
            ),
            hasReplyQuote: scene.replyingToMessage != nil,
            escapeStopsStreaming: true
        )
    }

    @discardableResult
    func handleKeyboardShortcut(
        _ key: HCComposerKeyboardShortcutPolicy.Key,
        hasMarkedText: Bool = false,
        canSend: Bool,
        streaming: Bool,
        stopping: Bool
    ) -> Bool {
        let action = HCComposerKeyboardShortcutPolicy.resolve(
            key: key,
            context: shortcutContext(
                hasMarkedText: hasMarkedText,
                canSend: canSend,
                streaming: streaming,
                stopping: stopping
            )
        )
        switch action {
        case .ignore:
            return false
        case .send:
            triggerSendDraft()
            return true
        case .sendSteer:
            triggerSendDraft(mode: .steer)
            return true
        case .applyCompletion:
            return applyCompletion()
        case .dismissCompletion:
            return dismissCompletion(hasMarkedText: hasMarkedText)
        case .clearReplyQuote:
            HCHaptics.light()
            withAnimation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion)) {
                scene.replyingToMessage = nil
            }
            return true
        case .stopStreaming:
            HCHaptics.medium()
            Task { await scene.stopActiveSession() }
            return true
        }
    }
}
