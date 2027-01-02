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
        return applyAutocompleteReplacement(
            options[autocompleteSelection].replacement,
            expectedDismissKey: trigger.dismissKey,
            expectedSessionKey: scene.activeSessionKey
        )
    }

    @discardableResult
    func applyAutocompleteReplacement(
        _ replacement: String,
        expectedDismissKey: String,
        expectedSessionKey: String?
    ) -> Bool {
        guard scene.activeSessionKey == expectedSessionKey else { return false }
        #if !canImport(UIKit) && canImport(AppKit)
        syncMacCaretSelection(for: scene.composerText)
        let originTextView = NSApp.keyWindow?.firstResponder as? NSTextView
        #endif
        guard let applied = ComposerAutocompleteTrigger.applying(
            replacement: replacement,
            to: scene.composerText,
            selection: composerCaretSelection,
            expectedDismissKey: expectedDismissKey
        ) else {
            return false
        }
        #if canImport(UIKit)
        compositionCommitter.pendingSelectionUTF16Offset = applied.cursorUTF16Offset
        composerCaretSelection = HCComposerAutocompleteTrigger.containsTriggerCandidate(applied.text)
            ? .caret(utf16Offset: applied.cursorUTF16Offset)
            : .endOfText
        #else
        composerCaretSelection = HCComposerAutocompleteTrigger.containsTriggerCandidate(applied.text)
            ? .caret(utf16Offset: applied.cursorUTF16Offset)
            : .endOfText
        #endif
        scene.composerText = applied.text
        dismissedAutocompleteKey = nil
        #if !canImport(UIKit) && canImport(AppKit)
        macCaretRestoreGeneration &+= 1
        let restoreGeneration = macCaretRestoreGeneration
        let targetOffset = applied.cursorUTF16Offset
        let expectedText = applied.text
        let originSessionKey = scene.activeSessionKey
        Task { @MainActor [weak originTextView] in
            guard macCaretRestoreGeneration == restoreGeneration,
                  scene.activeSessionKey == originSessionKey,
                  scene.composerText == expectedText,
                  let originTextView,
                  NSApp.keyWindow?.firstResponder as? NSTextView === originTextView,
                  originTextView.string == expectedText else { return }
            let clamped = min(max(0, targetOffset), (originTextView.string as NSString).length)
            originTextView.setSelectedRange(NSRange(location: clamped, length: 0))
            composerCaretSelection = HCComposerAutocompleteTrigger.containsTriggerCandidate(originTextView.string)
                ? .caret(utf16Offset: clamped)
                : .endOfText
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
        let modal = scene.escapeModalState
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
            escapeStopsStreaming: HCEscapeStopPolicy.shouldStop(
                isRunning: streaming,
                isStopping: stopping,
                modal: modal
            )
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
        let modal = scene.escapeModalState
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
            if key == .escape,
               !hasMarkedText,
               HCEscapeStopPolicy.resolveEscapeAction(
                isRunning: streaming,
                isStopping: stopping,
                modal: modal
               ) == .dismissInChatSearch {
                HCHaptics.light()
                scene.sidebarTransientState.inChatSearchVisible = false
                scene.sidebarTransientState.inChatSearchQuery = ""
                return true
            }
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
            let effectiveStopping = effectiveStoppingState(streaming: streaming, storeStopping: stopping)
            guard HCEscapeStopPolicy.shouldStop(
                isRunning: streaming,
                isStopping: effectiveStopping,
                modal: modal
            ) else {
                return false
            }
            return handleStopAction(streaming: streaming, storeStopping: effectiveStopping)
        }
    }
}
