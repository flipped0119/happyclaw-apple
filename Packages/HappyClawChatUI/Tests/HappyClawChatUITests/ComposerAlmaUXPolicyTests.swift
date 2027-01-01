import CoreGraphics
import Testing
import HappyClawChatUI
#if canImport(UIKit)
import SwiftUI
import UIKit
#endif

@Suite
struct ComposerAlmaUXPolicyTests {
    private typealias Toolbar = HCComposerToolbarPolicy
    private typealias Trigger = HCComposerAutocompleteTrigger
    private typealias Shortcut = HCComposerKeyboardShortcutPolicy
    private typealias Hold = HCComposerPostSendHoldPolicy

    @Test func dualActionsAdaptToWidth() {
        let narrow = Toolbar.resolve(
            isCompactWidth: true, isKeyboardActive: true, isStreaming: true, hasDraft: true, isSteerMode: true
        )
        #expect(!narrow.showsDismissKeyboardButton)
        #expect(narrow.isCompactModelControl)
        #expect(!narrow.showsEffortControl)
        #expect(narrow.stopButtonStyle == .secondaryOutlined)
        #expect(narrow.sendButtonGlyph == .steerBolt)
        #expect(narrow.sendButtonGlyph.systemImage == "bolt.fill")
        #expect(narrow.actionButtonSpacing == Toolbar.dualActionMinimumSpacing)
        #expect(narrow.actionButtonSpacing >= 6)

        let wide = Toolbar.resolve(isCompactWidth: false, isKeyboardActive: true, isStreaming: true, hasDraft: true)
        // FLP-463 removed the redundant standalone dismiss-keyboard toolbar button; dismissal
        // stays available via conversation tap, interactive scroll-dismiss, and VoiceOver action.
        #expect(!wide.showsDismissKeyboardButton)
        #expect(wide.modelControlStyle == .regular)
        #expect(wide.showsEffortControl)
        #expect(wide.stopButtonStyle == .secondaryOutlined)
        #expect(wide.actionButtonSpacing == 8)
        #expect(wide.sendButtonGlyph == .arrowUp)
        #expect(wide.sendButtonGlyph.systemImage == "arrow.up")
    }

    @Test func idleStreamingAndStopping() {
        let idle = Toolbar.resolve(isCompactWidth: true, isKeyboardActive: false, isStreaming: false, hasDraft: true)
        #expect(!idle.showsDismissKeyboardButton)
        #expect(!idle.isCompactModelControl)
        #expect(idle.showsEffortControl)
        #expect(idle.stopButtonStyle == .hidden)
        #expect(idle.actionButtonSpacing == 0)

        let empty = Toolbar.resolve(
            isCompactWidth: true, isKeyboardActive: true, isStreaming: true, hasDraft: false, isSteerMode: true
        )
        #expect(!empty.showsDismissKeyboardButton)
        #expect(empty.stopButtonStyle == .prominent)
        #expect(empty.actionButtonSpacing == 0)
        #expect(empty.sendButtonGlyph == .arrowUp)

        let stopping = Toolbar.resolve(
            isCompactWidth: true, isKeyboardActive: true, isStreaming: false,
            isStopping: true, hasDraft: true, isSteerMode: true
        )
        #expect(stopping.isCompactModelControl)
        #expect(stopping.stopButtonStyle == .secondaryOutlined)
        #expect(stopping.sendButtonGlyph == .arrowUp)
    }

    @Test func dismissKeyboardButtonAppearsOnlyForSoftwareKeyboardWithoutCrowdingCompactRun() {
        // Resting or hardware-keyboard-only focus never shows the dismiss button.
        let hardwareOnly = Toolbar.resolve(
            isCompactWidth: false, isKeyboardActive: true, isSoftwareKeyboardVisible: false,
            isStreaming: false, hasDraft: false
        )
        #expect(!hardwareOnly.showsDismissKeyboardButton)

        // Regular width (iPad / unfolded Duo) shows the button whenever software keyboard is up, even while streaming.
        let regularSoft = Toolbar.resolve(
            isCompactWidth: false, isKeyboardActive: true, isSoftwareKeyboardVisible: true,
            isStreaming: true, hasDraft: true, isSteerMode: true
        )
        #expect(regularSoft.showsDismissKeyboardButton)

        // Compact width (iPhone / Duo outer screen) shows the button while idle with software keyboard up...
        let compactIdleSoft = Toolbar.resolve(
            isCompactWidth: true, isKeyboardActive: true, isSoftwareKeyboardVisible: true,
            isStreaming: false, hasDraft: true, isSteerMode: false
        )
        #expect(compactIdleSoft.showsDismissKeyboardButton)

        // ...but yields when streaming/stopping or steer capsule is visible so short model name & queued pill never clip.
        let compactStreamingSoft = Toolbar.resolve(
            isCompactWidth: true, isKeyboardActive: true, isSoftwareKeyboardVisible: true,
            isStreaming: true, hasDraft: false, isSteerMode: false
        )
        #expect(!compactStreamingSoft.showsDismissKeyboardButton)

        let compactSteerSoft = Toolbar.resolve(
            isCompactWidth: true, isKeyboardActive: true, isSoftwareKeyboardVisible: true,
            isStreaming: false, hasDraft: false, isSteerMode: true
        )
        #expect(!compactSteerSoft.showsDismissKeyboardButton)
    }

    @Test func composerSwipeDownDismissesOnlyIntentionalDownwardGesturesWhileKeyboardActive() {
        typealias Swipe = HCComposerSwipeDismissPolicy
        // Clear downward swipe dismisses when keyboard active.
        #expect(Swipe.shouldDismiss(
            translation: CGSize(width: 6, height: 32),
            predictedEndTranslation: CGSize(width: 8, height: 48),
            isKeyboardActive: true
        ))
        // Fast downward flick below distance threshold still dismisses via predicted velocity.
        #expect(Swipe.shouldDismiss(
            translation: CGSize(width: 4, height: 18),
            predictedEndTranslation: CGSize(width: 6, height: 70),
            isKeyboardActive: true
        ))
        // Inactive keyboard never triggers.
        #expect(!Swipe.shouldDismiss(
            translation: CGSize(width: 0, height: 60),
            predictedEndTranslation: CGSize(width: 0, height: 120),
            isKeyboardActive: false
        ))
        // Upward or predominantly horizontal drags never trigger.
        #expect(!Swipe.shouldDismiss(
            translation: CGSize(width: 0, height: -40),
            predictedEndTranslation: CGSize(width: 0, height: -80),
            isKeyboardActive: true
        ))
        #expect(!Swipe.shouldDismiss(
            translation: CGSize(width: 50, height: 30),
            predictedEndTranslation: CGSize(width: 80, height: 45),
            isKeyboardActive: true
        ))
    }

    @Test func triggerTracksOnlyTokenBeforeCaret() throws {
        let text = "/go 试试 /skill\n@file"
        #expect(Trigger.detect(in: text, cursor: text.startIndex) == nil)
        let first = try #require(Trigger.detect(in: text, utf16Offset: 3))
        #expect(first == .slash(query: "go", range: text.startIndex..<text.index(text.startIndex, offsetBy: 3)))
        #expect(Trigger.detect(in: text, utf16Offset: 4) == nil)
        let middle = try #require(Trigger.detect(in: text, utf16Offset: "/go 试试 /sk".utf16.count))
        #expect(middle.tokenText == "/sk")
        #expect(middle.dismissKey == "slash:sk")
        #expect(String(text[middle.range]) == "/sk")
        let last = try #require(Trigger.detect(in: text, utf16Offset: nil))
        #expect(last == Trigger.detect(in: text))
        #expect(last.query == "file")
        #expect(last.dismissKey == "file:file")
        #expect(last.tokenText == "@file")
        #expect(Trigger.detect(in: "draft /skill")?.query == "skill")
        #expect(Trigger.detect(in: "draft @dir/file")?.query == "dir/file")
        #expect(Trigger.detect(in: "/")?.query == "")
        #expect(Trigger.detect(in: "@")?.query == "")
        // Non-empty range selection must suppress autocomplete even when draft ends with a trigger.
        #expect(Trigger.detect(in: "/clear", selection: .rangeSelection) == nil)
        #expect(Trigger.detect(in: "see @file", selection: .rangeSelection) == nil)
        #expect(Trigger.detect(in: "see @file", selection: .endOfText)?.query == "file")
        #expect(Trigger.detect(in: "see @file tail", selection: .caret(utf16Offset: 9))?.query == "file")
    }

    @Test(arguments: ["", " ", "draft ", "/usr/local/bin", "x /a/b", "@\"quoted\"", "a@file", "x/y"])
    func rejectsNonTriggers(_ text: String) {
        #expect(Trigger.detect(in: text) == nil)
    }

    @Test func utf16CursorSnapsBackward() {
        let text = "中 @😀e\u{301}尾"
        #expect(Trigger.cursorIndex(in: text, utf16Offset: -1) == text.startIndex)
        #expect(Trigger.cursorIndex(in: text, utf16Offset: .max) == text.endIndex)
        #expect(Trigger.detect(in: text, utf16Offset: 4)?.query == "")
        #expect(Trigger.detect(in: text, utf16Offset: 5)?.query == "😀")
        #expect(Trigger.detect(in: text, utf16Offset: 6)?.query == "😀")
        #expect(Trigger.detect(in: text, utf16Offset: 7)?.query == "😀é")
    }

    @Test func replacementPreservesSuffixAndReusesSpace() throws {
        let text = "🙂 前 @fi 后"
        let file = try #require(Trigger.detect(in: text, utf16Offset: "🙂 前 @fi".utf16.count))
        let result = try #require(Trigger.applying(replacement: "@文📄 ", to: text, range: file.range))
        #expect(result.text == "🙂 前 @文📄 后")
        #expect(result.cursorUTF16Offset == "🙂 前 @文📄 ".utf16.count)

        let draft = "试 /sk尾"
        let slash = try #require(Trigger.detect(in: draft, utf16Offset: 5))
        let inserted = try #require(Trigger.applying(replacement: "/skill ", to: draft, range: slash.range))
        #expect(inserted.text == "试 /skill 尾")
        #expect(inserted.cursorUTF16Offset == 9)
        #expect(Trigger.applying(replacement: "", to: "", range: slash.range) == nil)
    }

    @Test func reDetectingReplacementRejectsMutatedUnicodeDraftAndStaleRange() throws {
        let original = "请检查 @read 然后总结"
        let offset = "请检查 @read".utf16.count
        let trigger = try #require(Trigger.detect(in: original, selection: .caret(utf16Offset: offset)))
        // Matching live draft & selection succeeds.
        let ok = try #require(Trigger.applying(
            replacement: "@\"README.md\" ",
            to: original,
            selection: .caret(utf16Offset: offset),
            expectedDismissKey: trigger.dismissKey
        ))
        #expect(ok.text == "请检查 @\"README.md\" 然后总结")

        // Same-length or longer Unicode mutation changes token before replacement executes -> rejected cleanly.
        let mutated = "😀😀 @other 然后总结"
        #expect(Trigger.applying(
            replacement: "@\"README.md\" ",
            to: mutated,
            selection: .caret(utf16Offset: offset),
            expectedDismissKey: trigger.dismissKey
        ) == nil)

        // Direct range call with an index that splits a multi-byte scalar boundary in another string returns nil instead of trapping.
        let ascii = "abcdef"
        let midRange = ascii.index(ascii.startIndex, offsetBy: 1)..<ascii.index(ascii.startIndex, offsetBy: 3)
        let emojiTarget = "😀😀"
        #expect(Trigger.applying(replacement: "x", to: emojiTarget, range: midRange) == nil)
    }

    @Test func returnAndTab() {
        var context = Shortcut.Context()
        #expect(Shortcut.resolve(key: .commandReturn, context: context) == .ignore)
        #expect(Shortcut.resolve(key: .commandShiftReturn, context: context) == .ignore)
        #expect(Shortcut.resolve(key: .tab, context: context) == .ignore)
        context.canSend = true
        #expect(Shortcut.resolve(key: .commandShiftReturn, context: context) == .send)
        context.isStreaming = true
        #expect(Shortcut.resolve(key: .commandReturn, context: context) == .send)
        #expect(Shortcut.resolve(key: .commandShiftReturn, context: context) == .sendSteer)
        context.isSending = true
        #expect(Shortcut.resolve(key: .commandReturn, context: context) == .ignore)
        #expect(Shortcut.resolve(key: .commandShiftReturn, context: context) == .ignore)
        context.canApplyCompletion = true
        #expect(Shortcut.resolve(key: .tab, context: context) == .applyCompletion)
    }

    @Test func escapePriority() {
        var context = Shortcut.Context(isStreaming: true, showsAutocompleteOverlay: true, hasReplyQuote: true)
        #expect(Shortcut.resolve(key: .escape, context: context) == .dismissCompletion)
        context.showsAutocompleteOverlay = false
        #expect(Shortcut.resolve(key: .escape, context: context) == .clearReplyQuote)
        context.hasReplyQuote = false
        #expect(Shortcut.resolve(key: .escape, context: context) == .stopStreaming)
        context.isStopping = true
        #expect(Shortcut.resolve(key: .escape, context: context) == .ignore)
        context.isStopping = false
        context.escapeStopsStreaming = false
        #expect(Shortcut.resolve(key: .escape, context: context) == .ignore)
        #expect(Shortcut.resolve(key: .escape, context: .init()) == .ignore)
    }

    @Test func imeOwnsEveryShortcut() {
        let context = Shortcut.Context(
            hasMarkedText: true, canSend: true, isStreaming: true,
            showsAutocompleteOverlay: true, canApplyCompletion: true, hasReplyQuote: true
        )
        for key in [Shortcut.Key.commandReturn, .commandShiftReturn, .tab, .escape] {
            #expect(Shortcut.resolve(key: key, context: context) == .ignore)
        }
    }

    @Test func postSendPresentation() {
        #expect(Hold.holdDuration == .milliseconds(350))
        for holding in [true, false] {
            let shape = HCComposerPresentation.resolve(
                isDesktop: false, focused: false, hasDraft: false, hasAttachments: false,
                hasQueuedItems: false, holdingCardAfterSend: holding
            )
            #expect(shape == (holding ? .card : .capsule))
        }
        #expect(HCComposerPresentation.resolve(
            isDesktop: false, focused: false, hasDraft: false, hasAttachments: false,
            hasQueuedItems: true, holdingCardAfterSend: false
        ) == .capsule)
        #expect(HCComposerPresentation.isComposerFocusedForPresentation(
            isComposerFieldFocused: false, isKeyboardActive: true, isEditingQueuedItem: true
        ) == false)
        for (desktop, keyboard, focus, expected) in [
            (false, false, false, false), (false, true, false, true),
            (false, false, true, true), (true, true, true, false)
        ] {
            #expect(Hold.shouldHoldCardOnSend(
                isDesktop: desktop, isKeyboardActive: keyboard, isComposerFocused: focus
            ) == expected)
            #expect(Hold.shouldRestoreFocusAfterSend(
                isDesktop: desktop, isKeyboardActive: keyboard, wasComposerFocused: focus
            ) == expected)
        }
        #expect(Hold.shouldReleaseHold(isKeyboardActive: true, wasKeyboardActive: true, manualDismiss: true))
        #expect(Hold.shouldReleaseHold(isKeyboardActive: false, wasKeyboardActive: true, manualDismiss: false))
        #expect(!Hold.shouldReleaseHold(isKeyboardActive: false, wasKeyboardActive: false, manualDismiss: false))
        #expect(!Hold.shouldReleaseHold(isKeyboardActive: true, wasKeyboardActive: true, manualDismiss: false))
    }

    @Test func pasteFormattingAndStats() {
        let block = "  行\n\t🙂\n"
        #expect(HCComposerPastePolicy.expandBlock("", into: " \n") == " \n")
        for empty in ["", " \t\n"] {
            #expect(HCComposerPastePolicy.expandBlock(block, into: empty) == block)
        }
        for draft in ["前", "前\n", "前\n\n"] {
            #expect(HCComposerPastePolicy.expandBlock(block, into: draft) == "前\n\n" + block)
        }
        let paste = HCPastedTextBlock(text: block)
        #expect(paste.characterCount == 7)
        #expect(paste.statsSummary == "3 行 · 7 字")
        // Windows CRLF line endings count accurately as separate lines.
        let crlfPaste = HCPastedTextBlock(text: "line1\r\nline2\r\nline3")
        #expect(crlfPaste.lineCount == 3)
    }
}

#if canImport(UIKit)
@Suite
@MainActor
struct ComposerAlmaUIKitTests {
    private func makeCoordinator(
        selection: ((HCComposerCaretSelection) -> Void)? = nil
    ) -> HCComposerTextView.Coordinator {
        let parent = HCComposerTextView(
            text: .constant(""), isFocused: .constant(false), placeholder: "输入", lineLimit: 5,
            minHeight: 36, textColor: .primary, placeholderColor: .secondary,
            returnKeySends: true, completionNavigationActive: true, onReturn: { false },
            onMoveCompletion: { _ in }, onLargePaste: { _ in }, escapeCommandActive: true,
            onCommandReturn: {}, onCommandShiftReturn: {}, onTabCompletion: {}, onEscape: {},
            onSelectionChange: selection
        )
        return parent.makeCoordinator()
    }

    @Test func selectionReportsOnlyChangesWithCandidates() {
        var reports: [HCComposerCaretSelection] = []
        let coordinator = makeCoordinator { reports.append($0) }
        let view = HCComposerUITextView()
        func move(_ offset: Int, length: Int = 0) {
            view.selectedRange = NSRange(location: offset, length: length)
            coordinator.textViewDidChangeSelection(view)
        }

        view.text = "普通"
        move(1)
        move(2)
        #expect(reports.isEmpty)
        view.text = "/go"
        move(2)
        move(2)
        move(3)
        #expect(reports == [.caret(utf16Offset: 2), .caret(utf16Offset: 3)])
        view.text = "普通"
        move(1)
        move(2)
        #expect(reports == [.caret(utf16Offset: 2), .caret(utf16Offset: 3), .endOfText])
        view.text = "@🙂"
        coordinator.isApplyingExternalText = true
        move(1)
        coordinator.isApplyingExternalText = false
        move(3)
        move(1, length: 2)
        move(1, length: 2)
        #expect(reports == [
            .caret(utf16Offset: 2), .caret(utf16Offset: 3), .endOfText,
            .caret(utf16Offset: 3), .rangeSelection
        ])
    }

    @Test func pendingSelectionIsOneShot() {
        let committer = HCComposerCompositionCommitter()
        #expect(committer.consumePendingSelectionUTF16Offset() == nil)
        committer.pendingSelectionUTF16Offset = 0
        #expect(committer.consumePendingSelectionUTF16Offset() == 0)
        #expect(committer.pendingSelectionUTF16Offset == nil)
        committer.pendingSelectionUTF16Offset = 42
        #expect(committer.consumePendingSelectionUTF16Offset() == 42)
        #expect(committer.consumePendingSelectionUTF16Offset() == nil)
    }

    @Test func hardwareCommands() {
        let coordinator = makeCoordinator()
        let view = HCComposerUITextView()
        view.coordinator = coordinator
        func hasCommand(_ input: String, _ modifiers: UIKeyModifierFlags) -> Bool {
            (view.keyCommands ?? []).contains {
                $0.input == input && $0.modifierFlags == modifiers && $0.wantsPriorityOverSystemBehavior
            }
        }
        #expect(hasCommand("\r", .command))
        #expect(hasCommand("\r", [.command, .shift]))
        #expect(hasCommand("\r", .shift))
        #expect(hasCommand("\t", []))
        #expect(hasCommand(UIKeyCommand.inputEscape, []))
        coordinator.parent.completionNavigationActive = false
        coordinator.parent.escapeCommandActive = false
        #expect(!hasCommand("\t", []))
        #expect(!hasCommand(UIKeyCommand.inputEscape, []))
        coordinator.parent.completionDismissActive = true
        coordinator.parent.onEscape = nil
        #expect(hasCommand(UIKeyCommand.inputEscape, []))
    }
}
#endif
